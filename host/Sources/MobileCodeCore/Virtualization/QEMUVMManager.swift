import Foundation
import CryptoKit
import CQEMUBridge

public enum VMState: Equatable, Sendable {
    case stopped
    case preparingJIT
    case booting
    case running(GuestReadyPayload)
    case stopping
    case failed(String)
}

public struct VMConfiguration: Codable, Equatable, Sendable {
    /// Read-only baked Debian Bookworm Slim ARM64 backing image (`base-debian-arm64.qcow2`).
    public var baseImageURL: URL
    /// Writable CoW overlay (`user-overlay.qcow2`) storing `~/.claude`, `~/.codex`, caches.
    public var overlayImageURL: URL
    /// ARM64 Linux kernel Image path.
    public var kernelURL: URL
    /// Optional initrd path.
    public var initrdURL: URL?
    /// Host shared workspace directory (`Documents/Workspaces`, visible in iOS Files app).
    public var workspaceDirectoryURL: URL
    /// Optional QMP Unix socket path for dynamic Slirp rules & online disk resize.
    public var qmpSocketURL: URL?
    /// Optional dedicated sparse raw data disk (`user-data.img` -> `/dev/vdb` mounted at `/data`)
    /// for Agent CLIs, credentials, and package caches (survives base-image/overlay resets).
    public var dataDiskURL: URL?
    /// Virtual capacity of `dataDiskURL` in GiB (sparse on APFS; clamped to `4...128 GB`, default `16 GB`).
    public var dataDiskSizeGB: Int
    public static let minDataDiskSizeGB: Int = 4
    public static let maxDataDiskSizeGB: Int = 128
    public static let defaultDataDiskSizeGB: Int = 16
    public static let dataDiskPresetsGB: [Int] = [8, 16, 32, 64]
    /// Hard lower bound for VM RAM (MB).
    public static let minMemoryMB: UInt32 = 384
    /// Hard upper bound for VM RAM (MB).
    public static let maxMemoryMB: UInt32 = 4096
    /// Reserved host overhead (iOS SwiftUI + QEMU runtime + TCG JIT + buffers, MB).
    public static let fixedHostOverheadMB: Int = 500
    /// Share of post-overhead Jetsam headroom allocated to the guest VM.
    public static let memoryBudgetRatio: Double = 0.6

    /// Computes recommended VM RAM from the host process Jetsam limit:
    /// `VM RAM ≈ (processLimitMB - 500) * 0.6`, rounded down to a 64 MB multiple and clamped to `384...4096 MB`.
    /// Falls back to `512 MB` when `processLimitMB <= 0`.
    public static func recommendedMemoryMB(processLimitMB: Int) -> UInt32 {
        guard processLimitMB > 0 else { return 512 }
        let usable = max(0, processLimitMB - fixedHostOverheadMB)
        let raw = Int((Double(usable) * memoryBudgetRatio).rounded(.towardZero))
        let aligned = (raw / 64) * 64
        return UInt32(min(max(aligned, Int(minMemoryMB)), Int(maxMemoryMB)))
    }

    /// Computes recommended VM RAM from a `HostMemorySampler` (`available + footprint`).
    public static func recommendedMemoryMB(sampler: HostMemorySampler = MachHostMemorySampler()) -> UInt32 {
        let availableMB = Int(sampler.availableMemoryBytes() / 1_048_576)
        let footprintMB = Int(sampler.physFootprintBytes() / 1_048_576)
        return recommendedMemoryMB(processLimitMB: availableMB + footprintMB)
    }

    /// VM RAM bounded to 384..4096 MB (dynamically sized at startup via `(processLimitMB - 500) * 0.6`).
    public var memoryMB: UInt32
    /// Virtual CPU cores (default 2).
    public var vcpuCount: UInt32
    /// TCG JIT translation block buffer size in MB (default 64 MB).
    public var tcgTBSizeMB: UInt32
    /// Wait timeout for `guest.ready` notification during boot.
    public var bootTimeoutSeconds: TimeInterval
    /// Optional directory for `console.log` (guest serial console) and `qemu.log` (QEMU stderr).
    public var logDirectoryURL: URL?

    public init(
        baseImageURL: URL,
        overlayImageURL: URL,
        kernelURL: URL,
        initrdURL: URL? = nil,
        workspaceDirectoryURL: URL,
        qmpSocketURL: URL? = nil,
        dataDiskURL: URL? = nil,
        dataDiskSizeGB: Int = VMConfiguration.defaultDataDiskSizeGB,
        memoryMB: UInt32 = 512,
        vcpuCount: UInt32 = 2,
        tcgTBSizeMB: UInt32 = 64,
        bootTimeoutSeconds: TimeInterval = 15,
        logDirectoryURL: URL? = nil
    ) {
        self.baseImageURL = baseImageURL
        self.overlayImageURL = overlayImageURL
        self.kernelURL = kernelURL
        self.initrdURL = initrdURL
        self.workspaceDirectoryURL = workspaceDirectoryURL
        self.qmpSocketURL = qmpSocketURL
        self.dataDiskURL = dataDiskURL
        self.dataDiskSizeGB = min(max(dataDiskSizeGB, Self.minDataDiskSizeGB), Self.maxDataDiskSizeGB)
        self.memoryMB = min(max(memoryMB, Self.minMemoryMB), Self.maxMemoryMB)
        self.vcpuCount = max(vcpuCount, 1)
        self.tcgTBSizeMB = max(tcgTBSizeMB, 16)
        self.bootTimeoutSeconds = bootTimeoutSeconds
        self.logDirectoryURL = logDirectoryURL
    }
}

public enum QEMUVMError: Error, Equatable, Sendable {
    case baseImageMissing(String)
    case overlayCreationFailed(Int32)
    case qemuInitFailed
    case qemuStartFailed(Int32)
    case bootTimeout
    case qemuExited(String)
    case guestStalled(String)
    case invalidState(String)
}

/// Manages Layer 2 QEMU TCG VM lifecycle, QCOW2 CoW overlay creation/reset, Virtio-9P workspace directory,
/// and bridges to `VirtioSerialBus` & `SlirpPortForwarder`.
public actor QEMUVMManager {
    public private(set) var state: VMState = .stopped
    public let config: VMConfiguration
    public let bus: VirtioSerialBus
    public let portForwarder: SlirpPortForwarder

    private var instance: OpaquePointer?
    private var stateContinuations: [UUID: AsyncStream<VMState>.Continuation] = [:]
    private var notificationForwardTask: Task<Void, Never>?

    public init(
        config: VMConfiguration,
        bus: VirtioSerialBus = VirtioSerialBus(),
        portForwarder: SlirpPortForwarder = SlirpPortForwarder()
    ) {
        self.config = config
        self.bus = bus
        self.portForwarder = portForwarder
    }

    deinit {
        if let inst = instance {
            mc_qemu_destroy(inst)
        }
    }

    public func stateStream() -> AsyncStream<VMState> {
        let id = UUID()
        let current = state
        return AsyncStream { continuation in
            continuation.yield(current)
            stateContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateSubscriber(id: id) }
            }
        }
    }

    /// Ensure `Documents/Workspaces` exists on host and CoW `user-overlay.qcow2` is initialized.
    public func prepareStorage() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: config.workspaceDirectoryURL.path) {
            try fm.createDirectory(at: config.workspaceDirectoryURL, withIntermediateDirectories: true)
        }
        let overlayDir = config.overlayImageURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: overlayDir.path) {
            try fm.createDirectory(at: overlayDir, withIntermediateDirectories: true)
        }

        let baseID = Self.baseImageFingerprint(config.baseImageURL)
        let recorded = try? String(contentsOf: baseIDURL, encoding: .utf8)
        if !fm.fileExists(atPath: config.overlayImageURL.path) {
            try recreateOverlayImage()
        } else if let backing = Self.overlayBackingName(config.overlayImageURL), backing != backingFileName {
            // iOS changes the absolute container path between installs, so an overlay that recorded an
            // absolute backing path can no longer be opened. Overlays created before the switch to a
            // relative backing name are rebuilt (they only hold the empty CoW layer at that point).
            try recreateOverlayImage()
        } else if let baseID, recorded?.trimmingCharacters(in: .whitespacesAndNewlines) != baseID {
            // A CoW overlay is only valid on top of the exact base it was created from: after an app
            // update ships a different base image the old overlay would present a corrupt ext4
            // ("get root inode failed"). Installed CLIs and logins live in the overlay and are lost.
            try recreateOverlayImage()
        }
        if let baseID { try? baseID.write(to: baseIDURL, atomically: true, encoding: .utf8) }
        if let dataDiskURL = config.dataDiskURL {
            try GuestDataDisk.ensureSparseDisk(at: dataDiskURL, sizeGB: config.dataDiskSizeGB)
        }
    }

    /// Sidecar recording which base image the overlay was created from.
    private var baseIDURL: URL {
        config.overlayImageURL.appendingPathExtension("base-id")
    }

    /// Identity of a base image: size plus SHA-256 of its first and last 8 MB (the QCOW2 header,
    /// L1/refcount tables and tail clusters differ between any two image builds).
    static func baseImageFingerprint(_ url: URL) -> String? {
        let resolved = url.resolvingSymlinksInPath()
        guard let fh = try? FileHandle(forReadingFrom: resolved) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd() else { return nil }
        let chunk: UInt64 = 8 << 20
        var hasher = SHA256()
        try? fh.seek(toOffset: 0)
        if let head = try? fh.read(upToCount: Int(min(chunk, size))) { hasher.update(data: head) }
        if size > chunk {
            try? fh.seek(toOffset: max(chunk, size - chunk))
            if let tail = try? fh.read(upToCount: Int(chunk)) { hasher.update(data: tail) }
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return "\(size)-\(digest)"
    }

    /// Backing file recorded in the overlay: relative when base and overlay share a directory, so it
    /// survives container moves; QEMU resolves relative names against the overlay's directory.
    private var backingFileName: String {
        let base = config.baseImageURL
        return base.deletingLastPathComponent().standardizedFileURL == config.overlayImageURL.deletingLastPathComponent().standardizedFileURL
            ? base.lastPathComponent : base.path
    }

    /// Reads the backing file name from a QCOW2 header (offset 8: be64 offset, offset 16: be32 length).
    static func overlayBackingName(_ url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let hdr = try? fh.read(upToCount: 20), hdr.count == 20 else { return nil }
        let off = hdr[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let len = hdr[16..<20].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard off > 0, len > 0, len < 4096 else { return nil }
        try? fh.seek(toOffset: off)
        guard let name = try? fh.read(upToCount: Int(len)) else { return nil }
        return String(data: name, encoding: .utf8)
    }

    /// One-click sandbox reset: stops VM if running, wipes & recreates `user-overlay.qcow2` natively
    /// from read-only `base-debian-arm64.qcow2` without touching `Documents/Workspaces`.
    /// When `alsoResetDataDisk` is false (default), `/data` (`user-data.img`) with installed CLIs & logins is preserved.
    public func resetSandboxOverlay(alsoResetDataDisk: Bool = false) async throws {
        if state != .stopped {
            await stop()
        }
        try recreateOverlayImage()
        if alsoResetDataDisk, let dataURL = config.dataDiskURL {
            try? FileManager.default.removeItem(at: dataURL)
            try GuestDataDisk.ensureSparseDisk(at: dataURL, sizeGB: config.dataDiskSizeGB)
        }
    }

    /// Expands the sparse `/dev/vdb` data disk online (via QMP `block_resize` when running) or offline (`ftruncate`).
    public func resizeDataDisk(toGB newSizeGB: Int) async throws {
        guard let dataURL = config.dataDiskURL else {
            throw DataDiskError.notConfigured
        }
        let clampedGB = min(max(newSizeGB, VMConfiguration.minDataDiskSizeGB), VMConfiguration.maxDataDiskSizeGB)
        let currentGB: Int
        if let usage = GuestDataDisk.hostUsage(at: dataURL) {
            currentGB = Int((Double(usage.logicalBytes) / 1_073_741_824.0).rounded())
        } else {
            currentGB = config.dataDiskSizeGB
        }
        if clampedGB < currentGB {
            throw DataDiskError.shrinkUnsupported(currentGB: currentGB, requestedGB: clampedGB)
        }
        let newBytes = UInt64(clampedGB) * 1024 * 1024 * 1024
        if case .running = state, let inst = instance {
            let rc = "datadisk".withCString { devCStr in
                mc_qemu_block_resize(inst, devCStr, newBytes)
            }
            if rc != 0 {
                // Fallback: grow underlying sparse file so next boot picks it up, and report QMP error.
                try GuestDataDisk.ensureSparseDisk(at: dataURL, sizeGB: clampedGB)
                throw DataDiskError.hostFileOperationFailed("QMP block_resize failed (rc=\(rc)); 新容量将在重启后生效")
            }
        } else {
            try GuestDataDisk.ensureSparseDisk(at: dataURL, sizeGB: clampedGB)
        }
    }

    /// Boot the QEMU ARM64 TCG VM, attach Virtio-Serial Channel 0 & 1, and wait for `guest.ready`.
    /// When `awaitGuestReady` is false (e.g. embedded loopback tests), transitions straight to booting and returns channels.
    public func start(awaitGuestReady: Bool = true) async throws {
        guard case .stopped = state else {
            throw QEMUVMError.invalidState("VM must be stopped before starting")
        }

        try prepareStorage()
        transition(to: .booting)

        let inst = try createNativeInstance()
        self.instance = inst

        var channels = mc_qemu_channels_t(ch0_host_fd: -1, ch1_host_fd: -1)
        let rc = mc_qemu_start(inst, &channels)
        guard rc == 0 else {
            mc_qemu_destroy(inst)
            self.instance = nil
            transition(to: .failed("mc_qemu_start returned \(rc)"))
            throw QEMUVMError.qemuStartFailed(rc)
        }

        await bus.attach(ch0HostFD: channels.ch0_host_fd, ch1HostFD: channels.ch1_host_fd)
        await portForwarder.setBackend(QEMUSlirpBackend(manager: self))

        startNotificationMonitor()

        if awaitGuestReady {
            do {
                let ready = try await waitForGuestReady(timeout: config.bootTimeoutSeconds)
                transition(to: .running(ready))
            } catch let QEMUVMError.guestStalled(reason) {
                await stop()
                transition(to: .failed(reason))
                throw QEMUVMError.guestStalled(reason)
            } catch let QEMUVMError.qemuExited(reason) {
                await stop()
                transition(to: .failed(reason))
                throw QEMUVMError.qemuExited(reason)
            } catch {
                await stop()
                transition(to: .failed("Guest boot timed out waiting for guest.ready"))
                throw QEMUVMError.bootTimeout
            }
        }
    }

    /// Gracefully shut down Guest PID 1 and tear down QEMU instance + port forwards.
    public func stop() async {
        transition(to: .stopping)
        notificationForwardTask?.cancel()
        notificationForwardTask = nil

        // Best-effort graceful shutdown RPC to PID 1
        let _: JSONValue? = try? await bus.call(
            method: ACPMethod.guestShutdown,
            params: Optional<Int>.none,
            timeoutSeconds: 2
        )

        await portForwarder.removeAll()
        await portForwarder.setBackend(nil)
        await bus.detach()

        if let inst = instance {
            mc_qemu_stop(inst)
            mc_qemu_destroy(inst)
            instance = nil
        }
        transition(to: .stopped)
    }

    /// Build diagnostic QEMU command line arguments for logging or verification.
    /// How long the guest may stay silent on the serial console before boot is reported as stalled.
    public static let firstOutputWindowSeconds: TimeInterval = 45

    public nonisolated static func previewLaunchArguments(for config: VMConfiguration) -> [String] {
        var argvPtrs = [UnsafeMutablePointer<CChar>?](repeating: nil, count: 64)
        var argc: Int = 0

        config.kernelURL.path.withCString { kernelCStr in
            config.overlayImageURL.path.withCString { overlayCStr in
                config.workspaceDirectoryURL.path.withCString { wsCStr in
                    let qmpPath = config.qmpSocketURL?.path ?? ""
                    let dataPath = config.dataDiskURL?.path ?? ""
                    qmpPath.withCString { qmpCStr in
                        dataPath.withCString { dataCStr in
                            var cCfg = mc_qemu_config_t(
                                kernel_path: kernelCStr,
                                initrd_path: nil,
                                overlay_qcow2_path: overlayCStr,
                                workspace_host_path: wsCStr,
                                qmp_socket_path: qmpPath.isEmpty ? nil : qmpCStr,
                                memory_mb: config.memoryMB,
                                vcpu_count: config.vcpuCount,
                                tcg_tb_size_mb: config.tcgTBSizeMB,
                                enable_tcg_multi_thread: true,
                                enable_virtio_9p: true,
                                log_dir_path: nil,
                                data_disk_path: dataPath.isEmpty ? nil : dataCStr
                            )
                            argc = Int(mc_qemu_build_argv(
                                &cCfg,
                                "socket,id=ch0,fd=3",
                                "socket,id=ch1,fd=4",
                                &argvPtrs,
                                argvPtrs.count
                            ))
                        }
                    }
                }
            }
        }

        let result = (0..<argc).compactMap { idx -> String? in
            guard let ptr = argvPtrs[idx] else { return nil }
            return String(cString: ptr)
        }
        mc_qemu_free_argv(&argvPtrs, argc)
        return result
    }

    /// Exposes guest-side loopback FDs when running without `libqemu.a` (for integration tests).
    public func testLoopbackGuestFDs() -> (ch0: Int32, ch1: Int32)? {
        guard let inst = instance, !mc_qemu_has_native_libqemu() else { return nil }
        return (mc_qemu_get_test_guest_ch0_fd(inst), mc_qemu_get_test_guest_ch1_fd(inst))
    }

    // MARK: - Internal Slirp bridge

    fileprivate func addSlirpHostForward(bindAddress: String, hostPort: UInt16, guestPort: UInt16) throws {
        guard let inst = instance else { return }
        let rc = bindAddress.withCString { addrCStr in
            mc_qemu_slirp_add_hostfwd(inst, addrCStr, hostPort, guestPort)
        }
        if rc != 0 {
            throw SlirpForwardError.backendFailure(rc)
        }
    }

    fileprivate func removeSlirpHostForward(bindAddress: String, hostPort: UInt16) throws {
        guard let inst = instance else { return }
        let rc = bindAddress.withCString { addrCStr in
            mc_qemu_slirp_remove_hostfwd(inst, addrCStr, hostPort)
        }
        if rc != 0 {
            throw SlirpForwardError.backendFailure(rc)
        }
    }

    // MARK: - Private helpers

    private func recreateOverlayImage() throws {
        guard FileManager.default.fileExists(atPath: config.baseImageURL.path) else {
            throw QEMUVMError.baseImageMissing(config.baseImageURL.path)
        }
        let backingName = backingFileName
        try? FileManager.default.removeItem(at: config.overlayImageURL)
        let rc = config.baseImageURL.path.withCString { baseCStr in
            backingName.withCString { backingCStr in
                config.overlayImageURL.path.withCString { overlayCStr in
                    mc_qcow2_create_overlay(baseCStr, backingCStr, overlayCStr)
                }
            }
        }
        guard rc == 0 else {
            throw QEMUVMError.overlayCreationFailed(rc)
        }
    }

    private func createNativeInstance() throws -> OpaquePointer {
        var created: OpaquePointer?
        config.kernelURL.path.withCString { kernelCStr in
            config.overlayImageURL.path.withCString { overlayCStr in
                config.workspaceDirectoryURL.path.withCString { wsCStr in
                    let qmpPath = config.qmpSocketURL?.path ?? ""
                    qmpPath.withCString { qmpCStr in
                        let initrdPath = config.initrdURL?.path ?? ""
                        let logDir = config.logDirectoryURL?.path ?? ""
                        let dataPath = config.dataDiskURL?.path ?? ""
                        initrdPath.withCString { initrdCStr in
                          logDir.withCString { logCStr in
                            dataPath.withCString { dataCStr in
                              var cCfg = mc_qemu_config_t(
                                  kernel_path: kernelCStr,
                                  initrd_path: initrdPath.isEmpty ? nil : initrdCStr,
                                  overlay_qcow2_path: overlayCStr,
                                  workspace_host_path: wsCStr,
                                  qmp_socket_path: qmpPath.isEmpty ? nil : qmpCStr,
                                  memory_mb: config.memoryMB,
                                  vcpu_count: config.vcpuCount,
                                  tcg_tb_size_mb: config.tcgTBSizeMB,
                                  enable_tcg_multi_thread: true,
                                  enable_virtio_9p: true,
                                  log_dir_path: logDir.isEmpty ? nil : logCStr,
                                  data_disk_path: dataPath.isEmpty ? nil : dataCStr
                              )
                              created = mc_qemu_create(&cCfg)
                            }
                          }
                        }
                    }
                }
            }
        }
        guard let inst = created else {
            throw QEMUVMError.qemuInitFailed
        }
        return inst
    }

    private func waitForGuestReady(timeout: TimeInterval) async throws -> GuestReadyPayload {
        let stream = await bus.notificationStream()
        return try await withThrowingTaskGroup(of: GuestReadyPayload.self) { group in
            group.addTask {
                for await msg in stream {
                    if msg.method == ACPMethod.guestReady, let params = msg.params {
                        return try params.decode(GuestReadyPayload.self)
                    }
                }
                throw QEMUVMError.bootTimeout
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw QEMUVMError.bootTimeout
            }
            if let inst = self.instance, mc_qemu_has_native_libqemu() {
                // Fail fast when the QEMU thread dies (e.g. JIT buffer refused) instead of waiting out the timeout.
                let handle = UInt(bitPattern: inst)
                group.addTask {
                    while true {
                        try await Task.sleep(nanoseconds: 500_000_000)
                        guard let ptr = OpaquePointer(bitPattern: handle) else { continue }
                        let st = mc_qemu_get_state(ptr)
                        if st == MC_QEMU_STATE_ERROR || st == MC_QEMU_STATE_STOPPED {
                            throw QEMUVMError.qemuExited(String(cString: mc_qemu_last_error()))
                        }
                    }
                }
            }
            if let logDir = config.logDirectoryURL {
                // The guest kernel prints to the serial console within a second of starting. Silence
                // means the vCPU cannot run translated code — on iOS 26+ the JIT region was not
                // prepared by an attached debugger — so report that instead of waiting out the timeout.
                let console = logDir.appendingPathComponent("console.log")
                let window = min(timeout, Self.firstOutputWindowSeconds)
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
                    let size = (try? FileManager.default.attributesOfItem(atPath: console.path)[.size] as? NSNumber)?.intValue ?? 0
                    if size == 0 {
                        throw QEMUVMError.guestStalled(
                            "客体 \(Int(window)) 秒内没有任何串口输出：vCPU 无法执行 JIT 代码。" +
                            "iOS 26 及以上请确认 StikDebug 为 MobileCode 使用了 UTM 脚本（brk #0x69），然后重启 App。")
                    }
                    try await Task.sleep(nanoseconds: UInt64.max / 2)
                    throw QEMUVMError.bootTimeout
                }
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    private func startNotificationMonitor() {
        notificationForwardTask?.cancel()
        notificationForwardTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.bus.notificationStream()
            for await msg in stream {
                if msg.method == ACPMethod.networkPortsChanged,
                   let payload = try? msg.params?.decode(NetworkPortsPayload.self) {
                    _ = await self.portForwarder.syncGuestListeningPorts(payload.ports)
                }
            }
        }
    }

    private func transition(to newState: VMState) {
        state = newState
        for cont in stateContinuations.values {
            cont.yield(newState)
        }
    }

    private func removeStateSubscriber(id: UUID) {
        stateContinuations.removeValue(forKey: id)
    }
}

private struct QEMUSlirpBackend: SlirpForwardingBackend {
    weak var manager: QEMUVMManager?

    func addHostForward(bindAddress: String, hostPort: UInt16, guestPort: UInt16) async throws {
        try await manager?.addSlirpHostForward(bindAddress: bindAddress, hostPort: hostPort, guestPort: guestPort)
    }

    func removeHostForward(bindAddress: String, hostPort: UInt16) async throws {
        try await manager?.removeSlirpHostForward(bindAddress: bindAddress, hostPort: hostPort)
    }
}
