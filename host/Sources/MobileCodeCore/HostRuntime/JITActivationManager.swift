import Foundation
import CQEMUBridge

public enum JITActivationState: Equatable, Sendable {
    case idle
    case checking
    /// Process does not have `CS_DEBUGGED`; UI should guide user to open `stikDebugURL`.
    case needsStikDebugActivation(stikDebugURL: URL)
    /// Waiting for user to return from StikDebug (with LocalDevVPN) and re-check `CS_DEBUGGED`.
    case awaitingHandshakeReturn
    /// `CS_DEBUGGED` confirmed; preparing iOS 26+ TXM RX JIT region (`JIT26PrepareRegion`).
    case preparingTXMRegion
    /// JIT & TXM region ready for QEMU TCG initialization.
    case ready(regionSizeBytes: Int)
    /// Failed with actionable error message.
    case failed(String)
}

public protocol JITSystemProbe: Sendable {
    func isCSDebugged() -> Bool
    /// A debugger is attached right now (P_TRACED). On iOS 26+ (TXM) QEMU asks that debugger to
    /// prepare its JIT region with `brk #0x69`; without one the region stays unusable and the vCPU hangs.
    func isTraced() -> Bool
    /// Whether the OS requires the debugger-prepared JIT region (iOS 26+).
    func requiresAttachedDebugger() -> Bool
    func prepareTXMRegion(sizeBytes: Int) -> (ok: Bool, errorCode: Int32)
    func releaseTXMRegion()
}

/// Production Darwin probe calling `csops(CS_OPS_STATUS)` and `mc_jit_prepare_txm_region`.
public final class DarwinJITSystemProbe: JITSystemProbe, @unchecked Sendable {
    private let lock = NSLock()
    private var activeRegion = mc_txm_region_t(base_address: nil, region_size: 0, txm_authorized: false, error_code: 0)

    public init() {}

    deinit {
        releaseTXMRegion()
    }

    public func isCSDebugged() -> Bool {
        let status = mc_jit_query_status()
        return status.csops_succeeded && status.is_debugged
    }

    public func isTraced() -> Bool {
        mc_jit_query_status().is_traced
    }

    public func requiresAttachedDebugger() -> Bool {
        #if os(iOS) && !targetEnvironment(simulator)
        if #available(iOS 26, *) { return true }
        #endif
        return false
    }

    public func prepareTXMRegion(sizeBytes: Int) -> (ok: Bool, errorCode: Int32) {
        lock.lock()
        defer { lock.unlock() }
        if activeRegion.base_address != nil {
            mc_jit_release_txm_region(&activeRegion)
        }
        let region = mc_jit_prepare_txm_region(sizeBytes)
        activeRegion = region
        return (region.base_address != nil && region.txm_authorized, region.error_code)
    }

    public func releaseTXMRegion() {
        lock.lock()
        defer { lock.unlock() }
        if activeRegion.base_address != nil {
            mc_jit_release_txm_region(&activeRegion)
        }
    }
}

/// iOS 26+ TXM / StikDebug JIT Activation State Machine.
/// Verifies `CS_DEBUGGED`, builds StikDebug deep-link handshake URLs, prepares the TXM RX region,
/// and gates QEMU VM initialization until JIT is confirmed ready.
public actor JITActivationManager {
    public private(set) var state: JITActivationState = .idle

    private let probe: JITSystemProbe
    private let bundleIdentifier: String
    private let callbackScheme: String
    private let txmRegionBytes: Int
    private var continuations: [UUID: AsyncStream<JITActivationState>.Continuation] = [:]

    public init(
        probe: JITSystemProbe = DarwinJITSystemProbe(),
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.mobilecode.app",
        callbackScheme: String = "mobilecode",
        txmRegionBytes: Int = 64 * 1024 * 1024
    ) {
        self.probe = probe
        self.bundleIdentifier = bundleIdentifier
        self.callbackScheme = callbackScheme
        self.txmRegionBytes = txmRegionBytes
    }

    public func stateStream() -> AsyncStream<JITActivationState> {
        let id = UUID()
        let current = state
        return AsyncStream { continuation in
            continuation.yield(current)
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id: id) }
            }
        }
    }

    /// Cold-start entry point: checks `CS_DEBUGGED`; if active, prepares TXM RX region immediately;
    /// otherwise emits `.needsStikDebugActivation(stikDebugURL:)` for the UI to launch StikDebug.
    @discardableResult
    public func checkAndPrepareJIT() -> JITActivationState {
        transition(to: .checking)

        if !probe.isCSDebugged() {
            let url = buildStikDebugURL()
            transition(to: .needsStikDebugActivation(stikDebugURL: url))
            return state
        }

        if probe.requiresAttachedDebugger() && !probe.isTraced() {
            // JIT was enabled by attaching and immediately detaching (StikDebug's default script).
            // QEMU would skip its brk #0x69 request and the guest would hang with no output.
            transition(to: .failed(Self.detachedDebuggerMessage))
            return state
        }

        return prepareTXMRegion()
    }

    public static let detachedDebuggerMessage =
        "JIT 已开启，但调试器已经分离。iOS 26 及以上需要调试器保持附加，直到 QEMU 发出 brk #0x69 请求准备 JIT 区域。" +
        "请在 StikDebug 中为 MobileCode 选择 UTM 脚本（brk #0x69）后重新启动；开发时也可在 Mac 上运行 scripts/run-device-jit.sh。"

    /// Call when the frontend opens StikDebug via `UIApplication.shared.open(stikDebugURL)`.
    public func markStikDebugLaunched() {
        transition(to: .awaitingHandshakeReturn)
    }

    /// Call when the app returns to foreground or receives the `mobilecode://jit-ready` callback URL.
    @discardableResult
    public func handleReturnFromStikDebug() -> JITActivationState {
        return checkAndPrepareJIT()
    }

    /// Build the StikDebug deep-link handshake URL (for LocalDevVPN + iOS 26+ TXM enablement).
    public nonisolated func buildStikDebugURL() -> URL {
        var components = URLComponents()
        components.scheme = "stikdebug"
        components.host = "enable-jit"
        components.queryItems = [
            URLQueryItem(name: "bundle-id", value: bundleIdentifier),
            URLQueryItem(name: "pid", value: String(getpid())),
            URLQueryItem(name: "txm", value: "1"),
            URLQueryItem(name: "callback", value: "\(callbackScheme)://jit-ready"),
        ]
        return components.url ?? URL(string: "stikdebug://enable-jit")!
    }

    public func releaseJITResources() {
        probe.releaseTXMRegion()
        transition(to: .idle)
    }

    private func prepareTXMRegion() -> JITActivationState {
        transition(to: .preparingTXMRegion)
        let result = probe.prepareTXMRegion(sizeBytes: txmRegionBytes)
        if result.ok {
            transition(to: .ready(regionSizeBytes: txmRegionBytes))
        } else {
            transition(to: .failed("TXM JIT region preparation failed (errno=\(result.errorCode))"))
        }
        return state
    }

    private func transition(to newState: JITActivationState) {
        state = newState
        for cont in continuations.values {
            cont.yield(newState)
        }
    }

    private func removeSubscriber(id: UUID) {
        continuations.removeValue(forKey: id)
    }
}
