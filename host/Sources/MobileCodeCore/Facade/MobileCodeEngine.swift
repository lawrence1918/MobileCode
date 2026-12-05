import Foundation
import CGit2Bridge

/// Top-level unified entry point for the SwiftUI Frontend.
/// Coordinates Layer 2 (QEMU VM + Virtio-Serial + Slirp), Layer 3 (TXM JIT + Keep-Alive + Jetsam + OAuth + Notifications),
/// and Layer 4 (Control Plane + Restricted-Active Harness Scheduler + Git Worktrees + Approval Gateway + Native API Engine).
public final class MobileCodeEngine: @unchecked Sendable {
    public let vmManager: QEMUVMManager
    public let jitManager: JITActivationManager
    public let keepAliveManager: BackgroundKeepAliveManager
    public let memoryManager: JetsamMemoryManager
    public let oauthInterceptor: OAuthInterceptor
    public let controlPlane: AgentControlPlane
    public let notifications: LocalNotificationDispatcher
    /// Install / sign-in management for the guest agent CLIs.
    public let harnesses: HarnessManager
    /// Guest ACP bridge & per-session ACP JSON-RPC runtime manager (t3code style).
    public let acpBridge: ACPGuestBridge
    public let acpManager: ACPSessionManager

    private var telemetryLoopTask: Task<Void, Never>?
    private var ptyOAuthScanTask: Task<Void, Never>?
    private var diagnosticTasks: [Task<Void, Never>] = []
    /// `harness.log` beside `console.log`: PTY output + harness / process events, for device debugging.
    public let diagnostics: DiagnosticLog?

    public init(
        vmConfig: VMConfiguration,
        maxActiveHarnesses: Int = HarnessScheduler.defaultMaxActiveHarnesses,
        securityPolicy: SecurityPolicyLevel = .supervised,
        runtimeMode: AgentRuntimeMode? = nil,
        jitProbe: JITSystemProbe = DarwinJITSystemProbe(),
        keepAliveDriver: BackgroundKeepAliveDriver? = nil,
        memorySampler: HostMemorySampler = MachHostMemorySampler(),
        notifications: LocalNotificationDispatcher = SystemNotificationService(),
        gitBackend: GitOperationsBackend? = nil,
        nativeLLMTransport: NativeLLMTransport = OpenAICompatibleTransport(),
        harnessCredentials: HarnessCredentialStore = KeychainHarnessCredentialStore(),
        harnessRelays: HarnessRelayStore = UserDefaultsHarnessRelayStore()
    ) {
        let bus = VirtioSerialBus()
        let portForwarder = SlirpPortForwarder()
        let vmManager = QEMUVMManager(config: vmConfig, bus: bus, portForwarder: portForwarder)
        let jitManager = JITActivationManager(probe: jitProbe, txmRegionBytes: Int(vmConfig.tcgTBSizeMB) * 1024 * 1024)
        let diagnostics = vmConfig.logDirectoryURL.map { DiagnosticLog(url: $0.appendingPathComponent("harness.log")) }
        let keepAliveManager = BackgroundKeepAliveManager(driver: keepAliveDriver, diagnostics: diagnostics)
        let memoryManager = JetsamMemoryManager(sampler: memorySampler)
        let oauthInterceptor = OAuthInterceptor(portForwarder: portForwarder)

        let sessionStoreURL = (vmConfig.logDirectoryURL ?? vmConfig.overlayImageURL.deletingLastPathComponent())
            .appendingPathComponent("sessions.json")
        let approvals = ApprovalGateway(policy: securityPolicy, runtimeMode: runtimeMode, notifications: notifications)
        let acpBridge = ACPGuestBridge(bus: bus, portForwarder: portForwarder, diagnostics: diagnostics)
        let acpManager = ACPSessionManager(
            transportFactory: GuestBridgeACPTransportFactory(bridge: acpBridge),
            approvals: approvals,
            diagnostics: diagnostics
        )

        let scheduler = HarnessScheduler(
            bus: bus,
            maxActiveHarnesses: maxActiveHarnesses,
            vmMemoryLimitMB: Int(vmConfig.memoryMB),
            acpManager: acpManager
        )
        var resolvedGitBackend = gitBackend
        #if os(iOS)
        // iOS builds don't link libgit2; the guest's git works on the same Virtio-9P share.
        if resolvedGitBackend == nil && !mc_git2_is_available() {
            resolvedGitBackend = GuestGitBackend(bus: bus, workspacesRootURL: vmConfig.workspaceDirectoryURL)
        }
        #endif
        let worktrees = GitWorktreeManager(
            workspacesRootURL: vmConfig.workspaceDirectoryURL,
            guestMountPoint: "/workspace",
            backend: resolvedGitBackend
        )
        let nativeEngine = NativeAgentEngine(
            bus: bus,
            approvalGateway: approvals,
            transport: nativeLLMTransport
        )
        let controlPlane = AgentControlPlane(
            bus: bus,
            scheduler: scheduler,
            worktrees: worktrees,
            approvals: approvals,
            nativeEngine: nativeEngine,
            notifications: notifications,
            acpManager: acpManager,
            diagnostics: diagnostics,
            sessionStoreURL: sessionStoreURL
        )

        self.vmManager = vmManager
        self.jitManager = jitManager
        self.keepAliveManager = keepAliveManager
        self.memoryManager = memoryManager
        self.oauthInterceptor = oauthInterceptor
        self.controlPlane = controlPlane
        self.notifications = notifications
        self.harnesses = HarnessManager(bus: bus, credentials: harnessCredentials, relays: harnessRelays)
        self.acpBridge = acpBridge
        self.acpManager = acpManager
        self.diagnostics = diagnostics
    }

    // MARK: - Cold-Start Lifecycle

    /// Step 1: Verify `CS_DEBUGGED` & prepare TXM RX region; if ready, boot QEMU Debian VM & bind all buses.
    /// Returns the resulting `JITActivationState` so UI can redirect to StikDebug if `.needsStikDebugActivation`.
    @discardableResult
    public func coldStart(skipJITCheck: Bool = false, awaitGuestReady: Bool = true) async throws -> JITActivationState {
        await memoryManager.startMonitoringSystemPressure()
        await memoryManager.setMemoryPressureCallback { [weak self] level in
            await self?.controlPlane.handleMemoryPressure(level)
        }

        let jitState: JITActivationState
        if skipJITCheck {
            jitState = .ready(regionSizeBytes: Int(vmManager.config.tcgTBSizeMB) * 1024 * 1024)
        } else {
            jitState = await jitManager.checkAndPrepareJIT()
            guard case .ready = jitState else {
                return jitState
            }
        }

        await controlPlane.bindToBus()
        _ = await controlPlane.restorePersistedSessions()
        let harnesses = self.harnesses
        let controlPlane = self.controlPlane
        await controlPlane.setLaunchEnvironmentProvider { kind in await harnesses.launchEnvironment(for: kind) }
        await acpManager.setCallbacks(
            onAuthURL: { url in await harnesses.noteDetectedAuthURL(url) },
            onSessionExited: { sid, code, reason in
                await controlPlane.handleACPProcessExited(sessionID: sid, exitCode: code, reason: reason)
            }
        )
        await harnesses.attach()
        try await vmManager.start(awaitGuestReady: awaitGuestReady)
        startBackgroundConsumers()
        if awaitGuestReady, vmManager.config.dataDiskURL != nil {
            _ = await bootstrapDataDisk()
        }
        // Pre-warm the .playback + .mixWithOthers audio session while in the foreground so
        // locking the screen or switching apps transitions seamlessly into background keep-alive.
        await keepAliveManager.prewarmAudio()
        // Pre-warm the guest ACP bridge daemon in the background so the first session starts faster.
        let bridge = self.acpBridge
        Task { _ = try? await bridge.ensureReady() }
        _ = await notifications.requestAuthorization()
        return jitState
    }

    /// Gracefully shut down VM, stop background keep-alive, and release JIT resources.
    public func shutdown() async {
        telemetryLoopTask?.cancel()
        ptyOAuthScanTask?.cancel()
        telemetryLoopTask = nil
        ptyOAuthScanTask = nil

        await keepAliveManager.disengage()
        await memoryManager.stopMonitoringSystemPressure()
        await vmManager.stop()
        await jitManager.releaseJITResources()
    }

    // MARK: - Scene Lifecycle Hooks (Call from SwiftUI `scenePhase`)

    /// Call on `sceneWillResignActive` / `scenePhase == .inactive` (fires *before* screen lock completes):
    /// Eagerly locks in audio + location background assertions while the process still has foreground privileges.
    public func handleWillResignActive() async {
        if case .running = await vmManager.state {
            await keepAliveManager.engage()
        }
    }

    /// Call on `sceneDidEnterBackground`:
    /// 1. Slims frontend memory (releases WKWebView + pauses Metal terminal rendering).
    /// 2. Engages Dual-Insurance Keep-Alive (silent PCM audio + 3km cell-tower location) when VM is running.
    /// 3. Switches ApprovalGateway to dispatch iOS Local Notifications for high-risk actions.
    public func handleDidEnterBackground() async -> MemoryStatusReport {
        await controlPlane.approvals.setAppInBackground(true)
        let report = await memoryManager.handleSceneDidEnterBackground()
        if case .running = await vmManager.state {
            await keepAliveManager.engage()
        }
        return report
    }

    /// Call on `sceneWillEnterForeground`:
    /// Stops background location updates (keeping silent audio pre-warmed while VM is running),
    /// resumes frontend rendering, and checks StikDebug JIT return if pending.
    public func handleWillEnterForeground() async -> MemoryStatusReport {
        await controlPlane.approvals.setAppInBackground(false)
        let vmRunning: Bool
        if case .running = await vmManager.state { vmRunning = true } else { vmRunning = false }
        await keepAliveManager.enterForeground(keepAudioPrewarmed: vmRunning)
        if case .awaitingHandshakeReturn = await jitManager.state {
            _ = await jitManager.handleReturnFromStikDebug()
        }
        return await memoryManager.handleSceneWillEnterForeground()
    }

    // MARK: - Frontend Convenience Wiring

    public func registerFrontendDelegates(
        memorySlimming: FrontendMemorySlimmingDelegate?,
        webAuthPresenter: WebAuthenticationPresenter?
    ) async {
        await memoryManager.setSlimmingDelegate(memorySlimming)
        await oauthInterceptor.setPresenter(webAuthPresenter)
    }

    /// Raw Channel 0 PTY output stream for the SwiftUI Terminal Emulator.
    public func ptyOutputStream() async -> AsyncStream<Data> {
        await vmManager.bus.ptyOutputStream()
    }

    /// Send keyboard bytes from the SwiftUI Terminal Emulator to the active Guest PTY.
    public func sendTerminalInput(_ data: Data) async throws {
        try await vmManager.bus.writePTYInput(data)
    }

    /// Stages a user-selected archive (from Files app) into the Virtio-9P shared workspace under
    /// `.mc-imports/` so the guest can extract it directly without network or `npm`, then cleans up.
    public func installHarnessFromLocalArchive(_ kind: AgentProviderKind, hostArchiveURL: URL) async throws {
        let importsDir = vmManager.config.workspaceDirectoryURL
            .appendingPathComponent(".mc-imports", isDirectory: true)
        let fileName = "\(kind.rawValue)-\(UUID().uuidString.prefix(8)).tar.gz"
        let stagedHostURL = importsDir.appendingPathComponent(fileName)
        let guestPath = "/workspace/.mc-imports/\(fileName)"

        try await Task.detached(priority: .userInitiated) {
            let scoped = hostArchiveURL.startAccessingSecurityScopedResource()
            defer { if scoped { hostArchiveURL.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            try fm.createDirectory(at: importsDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: stagedHostURL.path) {
                try fm.removeItem(at: stagedHostURL)
            }
            try fm.copyItem(at: hostArchiveURL, to: stagedHostURL)
        }.value

        defer {
            try? FileManager.default.removeItem(at: stagedHostURL)
        }
        try await harnesses.installFromArchive(kind, guestArchivePath: guestPath)
    }

    /// Report the terminal emulator's grid size; the attached guest PTY (and future ones) follow it.
    public func setTerminalSize(rows: Int, cols: Int) async {
        await vmManager.bus.setTerminalSize(rows: UInt16(clamping: rows), cols: UInt16(clamping: cols))
    }

    // MARK: - Dedicated `/dev/vdb` (`/data`) Sparse Data Disk

    /// Formats (on first boot), mounts `/dev/vdb` at `/data`, grows ext4 if expanded offline, and
    /// migrates + bind-mounts `/root/{.local,.claude,.codex,.config,.cache,...}` onto `/data`.
    @discardableResult
    public func bootstrapDataDisk() async -> DataDiskStatus {
        guard let diskURL = vmManager.config.dataDiskURL else { return DataDiskStatus() }
        do {
            let res: ExecRunResult = try await vmManager.bus.call(
                method: ACPMethod.execRun,
                params: ExecRunParams(
                    command: GuestDataDisk.bootstrapScript,
                    shell: true,
                    cwd: "/",
                    timeoutMs: 120_000
                ),
                timeoutSeconds: 125
            )
            let status = GuestDataDisk.parseStatus(stdout: res.stdout, hostDiskURL: diskURL)
            await diagnostics?.note(
                "datadisk: bootstrap exit=\(res.exitCode) mounted=\(status.mounted) guest=\(status.guestUsedMB)/\(status.guestTotalMB)MB hostAlloc=\(status.hostAllocatedMB)/\(status.hostLogicalMB)MB cli=\(status.cliUsedMB)MB cache=\(status.cacheUsedMB)MB"
            )
            if !res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await diagnostics?.note("datadisk: bootstrap stderr: \(res.stderr.prefix(400))")
            }
            return status
        } catch {
            await diagnostics?.note("datadisk: bootstrap failed: \(error.localizedDescription)")
            return GuestDataDisk.parseStatus(stdout: "", hostDiskURL: diskURL)
        }
    }

    /// Queries live guest `/data` + host sparse APFS footprint.
    public func inspectDataDisk() async -> DataDiskStatus {
        let diskURL = vmManager.config.dataDiskURL
        guard case .running = await vmManager.state else {
            return GuestDataDisk.parseStatus(stdout: "", hostDiskURL: diskURL)
        }
        do {
            let res: ExecRunResult = try await vmManager.bus.call(
                method: ACPMethod.execRun,
                params: ExecRunParams(command: GuestDataDisk.inspectScript, shell: true, cwd: "/", timeoutMs: 15_000),
                timeoutSeconds: 20
            )
            return GuestDataDisk.parseStatus(stdout: res.stdout, hostDiskURL: diskURL)
        } catch {
            return GuestDataDisk.parseStatus(stdout: "", hostDiskURL: diskURL)
        }
    }

    /// Expands `/dev/vdb` (`user-data.img`) to `newSizeGB` (online via QMP `block_resize` + guest `resize2fs`
    /// when running, or offline `ftruncate` when stopped).
    public func expandDataDisk(toGB newSizeGB: Int) async throws -> DataDiskStatus {
        try await vmManager.resizeDataDisk(toGB: newSizeGB)
        let diskURL = vmManager.config.dataDiskURL
        guard case .running = await vmManager.state else {
            return GuestDataDisk.parseStatus(stdout: "", hostDiskURL: diskURL)
        }
        let res: ExecRunResult = try await vmManager.bus.call(
            method: ACPMethod.execRun,
            params: ExecRunParams(command: GuestDataDisk.resizeGuestScript, shell: true, cwd: "/", timeoutMs: 60_000),
            timeoutSeconds: 65
        )
        let status = GuestDataDisk.parseStatus(stdout: res.stdout, hostDiskURL: diskURL)
        await diagnostics?.note(
            "datadisk: expanded to \(newSizeGB)GB exit=\(res.exitCode) guest=\(status.guestUsedMB)/\(status.guestTotalMB)MB"
        )
        if res.exitCode != 0 {
            throw DataDiskError.guestOperationFailed(res.stderr.isEmpty ? "resize2fs exit \(res.exitCode)" : res.stderr)
        }
        return status
    }

    /// Clears disposable package/build caches on `/data` and runs `fstrim /data` to punch holes back to APFS.
    public func cleanDataDiskCachesAndTrim() async throws -> DataDiskStatus {
        let diskURL = vmManager.config.dataDiskURL
        let res: ExecRunResult = try await vmManager.bus.call(
            method: ACPMethod.execRun,
            params: ExecRunParams(command: GuestDataDisk.cleanCachesAndTrimScript, shell: true, cwd: "/", timeoutMs: 60_000),
            timeoutSeconds: 65
        )
        let status = GuestDataDisk.parseStatus(stdout: res.stdout, hostDiskURL: diskURL)
        await diagnostics?.note(
            "datadisk: cleaned caches & fstrim guest=\(status.guestUsedMB)/\(status.guestTotalMB)MB hostAlloc=\(status.hostAllocatedMB)MB"
        )
        return status
    }

    // MARK: - Private consumers

    private func startBackgroundConsumers() {
        telemetryLoopTask?.cancel()
        ptyOAuthScanTask?.cancel()

        telemetryLoopTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.vmManager.bus.notificationStream()
            for await msg in stream {
                switch msg.method {
                case ACPMethod.guestTelemetry:
                    if let snap = try? msg.params?.decode(GuestTelemetrySnapshot.self) {
                        _ = await self.memoryManager.updateGuestTelemetry(snap)
                    }
                case ACPMethod.processExited:
                    if let exited = try? msg.params?.decode(ProcessExitedPayload.self) {
                        await self.controlPlane.handleProcessExited(exited)
                    }
                default:
                    break
                }
            }
        }

        startDiagnostics()

        ptyOAuthScanTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.vmManager.bus.ptyOutputStream()
            for await chunk in stream {
                // Surface OAuth URLs printed inside regular sessions (e.g. `/login` in claude); the
                // user opens them from the app. Redirects to the guest's loopback reach the CLI via
                // Slirp hostfwd + PID 1's loopback relay, so no callback rewriting is needed.
                let flows = await self.oauthInterceptor.ingestPTYChunk(chunk)
                for flow in flows {
                    await self.harnesses.noteDetectedAuthURL(flow.authorizationURL)
                }
            }
        }
    }

    private func startDiagnostics() {
        for t in diagnosticTasks { t.cancel() }
        diagnosticTasks.removeAll()
        guard let log = diagnostics else { return }
        let bus = vmManager.bus
        let harnesses = self.harnesses
        diagnosticTasks.append(Task {
            await log.note("---- session start ----")
            for await chunk in await bus.ptyOutputStream() { await log.pty(chunk) }
        })
        diagnosticTasks.append(Task {
            for await msg in await bus.notificationStream() {
                switch msg.method {
                case ACPMethod.processExited, ACPMethod.guestOpenURL:
                    let detail = (try? msg.params.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }) ?? nil
                    await log.note("\(msg.method ?? "?") \(detail ?? "")")
                default: break
                }
            }
        })
        diagnosticTasks.append(Task {
            for await event in await harnesses.events() {
                switch event {
                case .status(let kind, let st): await log.note("status \(kind.rawValue): \(st.install) / \(st.auth)")
                case .login(let l): await log.note("login \(l.map { "\($0.kind.rawValue) \($0.method) \($0.phase) urls=\($0.urls.count)" } ?? "cleared")")
                case .operationFinished(let kind, let op, let ok, let detail): await log.note("\(op) \(kind.rawValue) ok=\(ok) \(detail)")
                case .openURLRequest(_, let sid): await log.note("open-url request session=\(sid ?? "-")")
                }
            }
        })
    }
}
