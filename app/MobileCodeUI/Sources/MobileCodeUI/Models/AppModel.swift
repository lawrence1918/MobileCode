import SwiftUI
import Observation
import MobileCodeCore
import CQEMUBridge

/// Transient progress line shown under a running turn (tool calls of the native engine or ACP agents).
public struct LiveEvent: Identifiable, Equatable {
    public enum State: Equatable { case running, done, denied }
    public let id: String
    public var tool: String
    public var detail: String
    public var state: State

    public init(id: String = UUID().uuidString, tool: String, detail: String, state: State) {
        self.id = id
        self.tool = tool
        self.detail = detail
        self.state = state
    }
}

/// A follow-up user prompt queued while an earlier turn is still executing on the same session.
public struct QueuedPrompt: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var text: String
    public let createdAt: Date

    public init(id: UUID = UUID(), text: String, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
    }
}

public struct Banner: Identifiable, Equatable {
    public enum Kind { case info, success, warning, error }
    public let id = UUID()
    public var kind: Kind
    public var text: String
}

public enum BootPhase: Equatable {
    case idle
    case checkingJIT
    case needsJIT(URL)
    case awaitingJITReturn
    case preparingJIT
    case booting
    case ready
    case failed(String)
}

/// Single source of truth for the SwiftUI layer. Bridges `MobileCodeEngine` actors/streams onto the main actor.
/// When the VM resources are not bundled (UI development, simulator without a guest image) it runs in
/// demo mode with seeded sessions so every screen stays explorable.
@MainActor
@Observable
public final class AppModel {
    public let engine: MobileCodeEngine?
    public var isDemo: Bool { engine == nil }

    public let media = MediaCenter()
    public let terminal = TerminalBuffer()
    /// Full VT emulator mirroring the guest PTY (TUIs need cursor addressing / alt screen).
    @ObservationIgnored let guestTerminal = GuestTerminal()

    public var boot: BootPhase = .idle
    public private(set) var bootLog: [String] = []
    private var consoleTail: Task<Void, Never>?
    public private(set) var guestInfo: GuestReadyPayload?

    public private(set) var sessions: [AgentSession] = []
    public var selectedSessionID: String?
    public private(set) var pendingPrompts: [String: String] = [:]
    /// Per-session follow-up prompt queue populated when the user submits while a turn is already running.
    public private(set) var queuedPrompts: [String: [QueuedPrompt]] = [:]
    /// Prompt scheduled to interrupt the current turn and execute immediately once cancellation settles.
    private var immediateInsertPrompts: [String: String] = [:]
    public private(set) var liveEvents: [String: [LiveEvent]] = [:]
    /// Live streaming assistant markdown text per session (ACP `agent_message_chunk`).
    public private(set) var streamingText: [String: String] = [:]
    /// Live streaming thinking/reasoning text per session (ACP `agent_thought_chunk`).
    public private(set) var streamingThought: [String: String] = [:]
    /// Live ACP plan entries per session.
    public private(set) var activePlan: [String: [ACPPlanEntry]] = [:]
    /// Live models advertised by each ACP session.
    public private(set) var acpModels: [String: [ACPSelectChoice]] = [:]
    /// Live reasoning efforts advertised by each ACP session.
    public private(set) var acpEfforts: [String: [ACPSelectChoice]] = [:]
    public private(set) var busySessions: Set<String> = []
    /// Sessions that already received a graceful cancel during the current turn; a second tap force-kills the process tree.
    private var cancelRequestedSessions: Set<String> = []
    /// Active Swift tasks awaiting `sendUserPrompt` per session, cancelled on close or force-interrupt.
    private var promptTasks: [String: Task<Void, Never>] = [:]
    /// Bumped whenever repositories on disk change so SwiftUI views refresh `repositories`.
    public private(set) var repositoriesRevision: Int = 0

    public private(set) var approvals: [PendingApproval] = []
    public private(set) var memory: MemoryStatusReport?
    public private(set) var dataDisk: DataDiskStatus?
    public private(set) var dataDiskSizeGB: Int
    public private(set) var dataDiskBusy: Bool = false
    public private(set) var keepAlive = KeepAliveStatus()
    public private(set) var portRules: [PortForwardRule] = []

    public private(set) var maxActiveHarnesses: Int
    public private(set) var policy: SecurityPolicyLevel
    /// Default t3code-style runtime permission mode applied to newly created sessions.
    public private(set) var defaultRuntimeMode: AgentRuntimeMode
    public var nativeConfig: NativeAgentConfig?

    public private(set) var harnessStatus: [AgentProviderKind: HarnessStatus] = [:]
    public private(set) var harnessLogin: HarnessLogin?
    /// URL a guest process asked to open outside a managed login (shown as a prompt card).
    public var pendingOpenURL: URL?

    public var banner: Banner?

    public let workspaceRoot: URL
    private var consumers: [Task<Void, Never>] = []
    private var bridge: FrontendBridge?
    private var demo: DemoScript?

    // MARK: Init

    public init(engine: MobileCodeEngine?, workspaceRoot: URL) {
        self.engine = engine
        self.workspaceRoot = workspaceRoot
        let defaults = UserDefaults.standard
        self.maxActiveHarnesses = Self.loadMaxActiveHarnesses(from: defaults)
        let savedPolicy = SecurityPolicyLevel(rawValue: defaults.string(forKey: "mc.policy") ?? "") ?? .supervised
        let savedMode = AgentRuntimeMode(rawValue: defaults.string(forKey: "mc.runtimeMode") ?? "") ?? savedPolicy.runtimeMode
        self.defaultRuntimeMode = savedMode
        self.policy = savedMode.legacyPolicyLevel
        let savedDiskGB = defaults.integer(forKey: "mc.dataDiskSizeGB")
        self.dataDiskSizeGB = savedDiskGB >= VMConfiguration.minDataDiskSizeGB ? savedDiskGB : VMConfiguration.defaultDataDiskSizeGB
        self.nativeConfig = NativeConfigStore.load()
        wireGuestTerminal()
    }

    private func wireGuestTerminal() {
        guestTerminal.onSend = { [weak self] data in
            guard let self else { return }
            if self.isDemo {
                if let s = String(data: data, encoding: .utf8) {
                    self.guestTerminal.feed(text: s.replacingOccurrences(of: "\r", with: "\r\n"))
                }
                return
            }
            Task { try? await self.engine?.sendTerminalInput(data) }
        }
        guestTerminal.onResize = { [weak self] cols, rows in
            guard let engine = self?.engine else { return }
            Task { await engine.setTerminalSize(rows: rows, cols: cols) }
        }
        guestTerminal.onOpenLink = { [weak self] url in self?.openAuthURL(url) }
    }

    /// Builds the production engine when the guest image + kernel are bundled; otherwise returns a demo model.
    public static func makeDefault() -> AppModel {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let workspaces = docs.appendingPathComponent("Workspaces", isDirectory: true)
        try? fm.createDirectory(at: workspaces, withIntermediateDirectories: true)
        try? fm.createDirectory(at: support.appendingPathComponent("vm"), withIntermediateDirectories: true)

        guard let base = Bundle.main.url(forResource: "base-debian-arm64", withExtension: "qcow2"),
              let kernel = Bundle.main.url(forResource: "Image", withExtension: nil) else {
            return AppModel(engine: nil, workspaceRoot: workspaces)
        }
        let defaults = UserDefaults.standard
        let vmDir = support.appendingPathComponent("vm", isDirectory: true)
        // The bundle path changes with every install, so the overlay's backing file points at a stable
        // symlink in Application Support that is refreshed on each launch.
        let baseLink = vmDir.appendingPathComponent("base-debian-arm64.qcow2")
        try? fm.removeItem(at: baseLink)
        try? fm.createSymbolicLink(at: baseLink, withDestinationURL: base)
        // AF_UNIX paths are limited to 104 bytes; the tmp dir keeps the QMP socket path short.
        let qmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("qmp.sock")
        let procMem = ProcessMemorySnapshot.current()
        let vmMemoryMB = VMConfiguration.recommendedMemoryMB(processLimitMB: procMem.limitMB)
        let savedDiskGB = defaults.integer(forKey: "mc.dataDiskSizeGB")
        let dataDiskSizeGB = savedDiskGB >= VMConfiguration.minDataDiskSizeGB ? savedDiskGB : VMConfiguration.defaultDataDiskSizeGB
        let config = VMConfiguration(
            baseImageURL: baseLink,
            overlayImageURL: vmDir.appendingPathComponent("user-overlay.qcow2"),
            kernelURL: kernel,
            workspaceDirectoryURL: workspaces,
            qmpSocketURL: qmp,
            dataDiskURL: vmDir.appendingPathComponent("user-data.img"),
            dataDiskSizeGB: dataDiskSizeGB,
            memoryMB: vmMemoryMB, vcpuCount: 2, tcgTBSizeMB: 64,
            bootTimeoutSeconds: 600,
            logDirectoryURL: vmDir
        )
        let savedPolicy = SecurityPolicyLevel(rawValue: defaults.string(forKey: "mc.policy") ?? "") ?? .supervised
        let savedMode = AgentRuntimeMode(rawValue: defaults.string(forKey: "mc.runtimeMode") ?? "") ?? savedPolicy.runtimeMode
        let engine = MobileCodeEngine(
            vmConfig: config,
            maxActiveHarnesses: loadMaxActiveHarnesses(from: defaults),
            securityPolicy: savedMode.legacyPolicyLevel,
            runtimeMode: savedMode,
            keepAliveDriver: PlatformKeepAliveDriver()
        )
        return AppModel(engine: engine, workspaceRoot: workspaces)
    }

    // MARK: Derived

    public var selectedSession: AgentSession? {
        sessions.first { $0.id == selectedSessionID }
    }

    public func approvals(for sessionID: String) -> [PendingApproval] {
        approvals.filter { $0.sessionID == sessionID }
    }

    public var repositories: [URL] {
        _ = repositoriesRevision
        if isDemo { return DemoScript.repositories(root: workspaceRoot) }
        let fm = FileManager.default
        let children = (try? fm.contentsOfDirectory(at: workspaceRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return children.filter {
            !$0.lastPathComponent.hasPrefix(".") &&
            fm.fileExists(atPath: $0.appendingPathComponent(".git").path)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func refreshRepositories() {
        repositoriesRevision &+= 1
    }

    /// Creates `Workspaces/<name>` as an empty Git repository (git runs in the VM on iOS).
    public func createRepository(named name: String) async -> URL? {
        guard let engine else { show(.info, L10n.tr("演示模式下无法创建仓库", "Cannot create repositories in Demo mode")); return nil }
        do {
            let url = try await engine.controlPlane.worktrees.createRepository(named: name)
            repositoriesRevision &+= 1
            show(.success, L10n.tr("已创建仓库 \(url.lastPathComponent)", "Created repository \(url.lastPathComponent)"))
            return url
        } catch {
            show(.error, error.localizedDescription)
            return nil
        }
    }

    // MARK: Boot

    public func start() async {
        guard boot == .idle || boot.isRetryable else { return }
        let mem = ProcessMemorySnapshot.current()
        print(mem.logLine)
        let vmRamMB: UInt32
        if let engine {
            vmRamMB = await engine.vmManager.config.memoryMB
        } else {
            vmRamMB = VMConfiguration.recommendedMemoryMB(processLimitMB: mem.limitMB)
        }
        log("host: app memory limit ≈\(mem.limitMB) MB (device \(mem.deviceMB) MB) → vm ram \(vmRamMB) MB")
        guard let engine else {
            await runDemoBoot()
            return
        }
        log("mobilecode \(Self.version) · host \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
        var probe = [CChar](repeating: 0, count: 256)
        mc_jit_probe(&probe, probe.count)
        log("jit probe: " + String(cString: probe))
        if bridge == nil {
            let bridge = FrontendBridge(model: self)
            self.bridge = bridge
            await engine.registerFrontendDelegates(memorySlimming: bridge, webAuthPresenter: bridge)
            subscribeBootStreams(engine)
        }
        boot = .checkingJIT
        do {
            let state = try await engine.coldStart()
            switch state {
            case .needsStikDebugActivation(let url):
                boot = .needsJIT(url)
                return
            case .failed(let msg):
                boot = .failed(msg)
                return
            default:
                break
            }
            let applied = await engine.controlPlane.scheduler.updateMaxActiveHarnesses(maxActiveHarnesses)
            let limitDesc = applied.isUnrestricted ? "unrestricted" : "\(applied.maxActiveHarnesses)"
            log("scheduler: max active harnesses = \(limitDesc)")
            if let cfg = nativeConfig { await engine.controlPlane.setDefaultNativeConfig(cfg) }
            startRuntimeConsumers(engine)
            boot = .ready
        } catch {
            boot = .failed(String(describing: error))
            log("error: \(error)")
        }
    }

    public func openStikDebug(_ url: URL) {
        UIApplication.shared.open(url)
        boot = .awaitingJITReturn
        Task { await engine?.jitManager.markStikDebugLaunched() }
    }

    /// Skip the boot screen without a VM (UI exploration / Native API only).
    public func continueWithoutVM() {
        boot = .ready
        log("continuing without guest VM – native API sessions only")
        if let cp = engine?.controlPlane {
            Task {
                let restored = await cp.restorePersistedSessions()
                self.sessions = restored.sessions
                if self.selectedSessionID == nil {
                    self.selectedSessionID = restored.focusedSessionID ?? restored.sessions.first?.id
                }
            }
        }
    }

    public func handleScenePhase(_ phase: ScenePhase) {
        guard let engine else { return }
        switch phase {
        case .inactive:
            var taskID: UIBackgroundTaskIdentifier = .invalid
            taskID = UIApplication.shared.beginBackgroundTask(withName: "MobileCodeResignActive") {
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }
            Task {
                await engine.handleWillResignActive()
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }
        case .background:
            var taskID: UIBackgroundTaskIdentifier = .invalid
            taskID = UIApplication.shared.beginBackgroundTask(withName: "MobileCodeEnterBackground") {
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }
            Task {
                _ = await engine.handleDidEnterBackground()
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }
        case .active:
            Task {
                _ = await engine.handleWillEnterForeground()
                media.webViewsSuspended = false
                if case .awaitingJITReturn = boot { boot = .idle; await start() }
            }
        @unknown default:
            break
        }
    }

    /// Requests iOS background location authorization for the fallback keep-alive channel
    /// (or opens system Settings if previously denied).
    public func requestBackgroundLocationPermission() {
        if keepAlive.locationAuth == .denied {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
            return
        }
        guard let engine else {
            show(.info, L10n.tr("演示模式无需定位权限", "Location permission is not needed in Demo mode"))
            return
        }
        Task {
            await engine.keepAliveManager.requestLocationAuthorization()
        }
    }

    private func subscribeBootStreams(_ engine: MobileCodeEngine) {
        consumers.append(Task { [weak self] in
            for await state in await engine.jitManager.stateStream() {
                guard let self else { return }
                switch state {
                case .checking: self.log("jit: checking CS_DEBUGGED…")
                case .needsStikDebugActivation: self.log("jit: not debugged – StikDebug handshake required")
                case .awaitingHandshakeReturn: self.log("jit: waiting for return from StikDebug")
                case .preparingTXMRegion:
                    self.log("jit: preparing TXM RX region")
                    if self.boot == .checkingJIT || self.boot == .idle { self.boot = .preparingJIT }
                case .ready(let bytes): self.log("jit: ready (\(bytes / 1_048_576) MB region)")
                case .failed(let m): self.log("jit: failed – \(m)")
                case .idle: break
                }
            }
        })
        consumers.append(Task { [weak self] in
            for await state in await engine.vmManager.stateStream() {
                guard let self else { return }
                switch state {
                case .booting:
                    self.log("qemu: booting debian arm64 (tcg, multi-thread)")
                    if self.boot != .ready { self.boot = .booting }
                    if let dir = await engine.vmManager.config.logDirectoryURL { self.tailGuestConsole(in: dir) }
                case .running(let info):
                    self.guestInfo = info
                    self.log("guest: \(info.kernelRelease) ready in \(info.bootDurationMs) ms, workspace=\(info.workspacePath)")
                case .failed(let m): self.log("qemu: failed – \(m)")
                case .stopping: self.log("qemu: stopping")
                case .stopped, .preparingJIT: break
                }
            }
        })
    }

    private func startRuntimeConsumers(_ engine: MobileCodeEngine) {
        let cp = engine.controlPlane
        consumers.append(Task { [weak self] in
            for await event in await cp.eventStream() { self?.handle(event) }
        })
        consumers.append(Task { [weak self] in
            for await list in await cp.approvals.pendingApprovalsStream() {
                withAnimation(.snappy) { self?.approvals = list }
            }
        })
        consumers.append(Task { [weak self] in
            for await report in await engine.memoryManager.reportStream() { self?.memory = report }
        })
        consumers.append(Task { [weak self] in
            for await status in await engine.keepAliveManager.statusStream() { self?.keepAlive = status }
        })
        consumers.append(Task { [weak self] in
            for await chunk in await engine.ptyOutputStream() {
                self?.terminal.append(chunk)
                self?.guestTerminal.feed(chunk)
            }
        })
        consumers.append(Task { [weak self] in
            for await event in await engine.harnesses.events() { self?.handleHarness(event) }
        })
        Task { await engine.harnesses.refresh() }
        Task { self.dataDisk = await engine.inspectDataDisk() }
        // Port-forward rules → auto-pop web preview for newly started dev servers.
        consumers.append(Task { [weak self] in
            while !Task.isCancelled {
                let rules = await engine.vmManager.portForwarder.activeRules()
                self?.ingestPortRules(rules)
                try? await Task.sleep(for: .seconds(2))
            }
        })
        Task {
            let restored = await cp.restorePersistedSessions()
            self.sessions = restored.sessions
            if self.selectedSessionID == nil || !restored.sessions.contains(where: { $0.id == self.selectedSessionID }) {
                self.selectedSessionID = restored.focusedSessionID ?? restored.sessions.first?.id
            }
        }
    }

    private func ingestPortRules(_ rules: [PortForwardRule]) {
        let userRules = rules.filter { $0.purpose != .acpBridge }
        let known = Set(portRules.map(\.id))
        // OAuth callback servers (codex login on :1455 …) are forwarded too; don't pop previews for them.
        let loginRunning = harnessLogin?.isActive == true
        for rule in userRules where !known.contains(rule.id) && rule.purpose == .devServer && !loginRunning {
            // dsh's web app only accepts the `localhost` host name.
            let url = rule.guestPort == AgentProviderKind.dshWebPort
                ? URL(string: "http://localhost:\(rule.hostPort)") : rule.localURL
            if let url {
                media.publish(MediaItem(kind: .webPreview(url), title: "localhost:\(rule.guestPort)",
                                        subtitle: url.absoluteString, sessionID: nil))
            }
        }
        portRules = userRules
    }

    private func handle(_ event: ControlPlaneEvent) {
        switch event {
        case .sessionCreated(let s), .sessionUpdated(let s):
            upsert(s)
        case .sessionRemoved(let id):
            sessions.removeAll { $0.id == id }
            streamingText.removeValue(forKey: id)
            streamingThought.removeValue(forKey: id)
            liveEvents.removeValue(forKey: id)
            activePlan.removeValue(forKey: id)
            acpModels.removeValue(forKey: id)
            if selectedSessionID == id { selectedSessionID = sessions.first?.id }
        case .harnessEvicted(let id, let policy):
            let title = sessions.first { $0.id == id }?.title ?? id
            show(.warning, L10n.tr(
                "「\(title)」已\(policy == .freezeSIGSTOP ? "冻结 (SIGSTOP)" : "回收")以释放内存",
                "\"\(title)\" was \(policy == .freezeSIGSTOP ? "frozen (SIGSTOP)" : "recycled") to free memory"
            ))
        case .providerHandedOff(_, let from, let to):
            show(.info, L10n.tr("已移交：\(from.shortName) → \(to.shortName)", "Handed off: \(from.shortName) → \(to.shortName)"))
        case .nativeAgentEvent(let id, let evt):
            handleNative(evt, sessionID: id)
        case .acpTurnEvent(let id, let evt):
            handleACPEvent(evt, sessionID: id)
        }
    }

    private func handleACPEvent(_ evt: ACPTurnEvent, sessionID: String) {
        switch evt {
        case .assistantDelta(let chunk):
            streamingText[sessionID, default: ""] += chunk
        case .thoughtDelta(let chunk):
            streamingThought[sessionID, default: ""] += chunk
        case .toolCallUpdated(let tc):
            var list = liveEvents[sessionID] ?? []
            let state: LiveEvent.State = switch tc.status {
            case .pending, .inProgress: .running
            case .completed: .done
            case .failed: .denied
            }
            let detail = tc.detail.isEmpty ? tc.title : tc.detail
            if let idx = list.firstIndex(where: { $0.id == tc.toolCallID }) {
                list[idx].tool = tc.title
                list[idx].detail = detail
                list[idx].state = state
            } else {
                list.append(LiveEvent(id: tc.toolCallID, tool: tc.title, detail: detail, state: state))
            }
            liveEvents[sessionID] = list
        case .planUpdated(let entries):
            activePlan[sessionID] = entries
        case .configOptionsUpdated(let opts):
            if let m = opts.first(where: { $0.category == "model" || $0.id == "model" }), !m.options.isEmpty {
                acpModels[sessionID] = m.options
            }
        case .notice(let text):
            show(.info, text)
        case .turnCompleted:
            streamingText.removeValue(forKey: sessionID)
            streamingThought.removeValue(forKey: sessionID)
            liveEvents.removeValue(forKey: sessionID)
            Task { await refreshDiff(sessionID: sessionID, autoPresent: true) }
        case .turnFailed(let reason):
            streamingText.removeValue(forKey: sessionID)
            streamingThought.removeValue(forKey: sessionID)
            liveEvents.removeValue(forKey: sessionID)
            show(.error, reason)
        }
    }

    private func handleNative(_ evt: NativeAgentEvent, sessionID: String) {
        var list = liveEvents[sessionID] ?? []
        switch evt {
        case .toolStarted(let name, let summary):
            list.append(LiveEvent(tool: name, detail: summary, state: .running))
        case .toolFinished(let name, let preview, let approved):
            if let idx = list.lastIndex(where: { $0.tool == name && $0.state == .running }) {
                list[idx].state = approved ? .done : .denied
                if !preview.isEmpty { list[idx].detail += "\n" + preview }
            }
        case .assistantMessage:
            break
        case .completed:
            list.removeAll()
            Task { await refreshDiff(sessionID: sessionID, autoPresent: true) }
        }
        liveEvents[sessionID] = list
    }

    private func upsert(_ s: AgentSession) {
        if let idx = sessions.firstIndex(where: { $0.id == s.id }) { sessions[idx] = s } else { sessions.insert(s, at: 0) }
        if selectedSessionID == nil { selectedSessionID = s.id }
    }

    // MARK: Session actions

    /// Creates and activates a session. Returns `nil` on success, or a human-readable error message on failure.
    @discardableResult
    public func createSession(title: String, repository: URL, provider: AgentProviderKind,
                              modelID: String?, effort: String? = nil,
                              runtimeMode: AgentRuntimeMode? = nil, isolated: Bool) async -> String? {
        let chosenMode = runtimeMode ?? defaultRuntimeMode
        if let demo {
            var s = demo.createSession(title: title, repository: repository, provider: provider, modelID: modelID)
            s.reasoningEffort = effort
            s.runtimeMode = chosenMode
            upsert(s)
            selectedSessionID = s.id
            if provider == .interactiveShell { publishTerminal(for: s) }
            return nil
        }
        guard let engine else { return L10n.tr("虚拟机未启动", "VM is not running") }
        let cp = engine.controlPlane
        var createdSessionID: String?
        do {
            await engine.diagnostics?.note("ui: createSession provider=\(provider.rawValue) repo=\(repository.lastPathComponent) mode=\(chosenMode.rawValue) isolated=\(isolated)")
            let s = try await cp.createSession(title: title, repositoryHostURL: repository, provider: provider,
                                                modelID: modelID, reasoningEffort: effort,
                                                runtimeMode: chosenMode, useIsolatedWorktree: isolated)
            createdSessionID = s.id
            let active = try await cp.activateSession(s.id)
            upsert(active)
            selectedSessionID = active.id
            if provider.usesACP {
                let models = await cp.availableModels(for: active.id)
                if !models.isEmpty { acpModels[active.id] = models }
                let efforts = await cp.availableEfforts(for: active.id)
                if !efforts.isEmpty { acpEfforts[active.id] = efforts }
            } else if provider == .interactiveShell {
                publishTerminal(for: active)
            }
            return nil
        } catch {
            let msg = error.localizedDescription
            await engine.diagnostics?.note("ui: createSession failed provider=\(provider.rawValue): \(msg)")
            // Clean up the newly created empty session/worktree so failed attempts don't leave broken sessions behind.
            if let sid = createdSessionID {
                try? await cp.closeSession(sid, removeWorktree: isolated)
                sessions.removeAll { $0.id == sid }
                if selectedSessionID == sid { selectedSessionID = sessions.first?.id }
            }
            show(.error, L10n.tr("创建会话失败：\(msg)", "Failed to create session: \(msg)"))
            return msg
        }
    }

    public func select(_ sessionID: String) {
        selectedSessionID = sessionID
        guard let engine, let s = sessions.first(where: { $0.id == sessionID }) else { return }
        Task { await engine.controlPlane.setFocusedSession(sessionID) }
        if s.runtimeState == .frozen || s.runtimeState == .recycled || s.runtimeState == .exited {
            Task {
                do { upsert(try await engine.controlPlane.activateSession(sessionID)) }
                catch { show(.error, L10n.tr("唤醒会话失败：\(error.localizedDescription)", "Failed to wake session: \(error.localizedDescription)")) }
            }
        }
    }

    public func queuedPrompts(for sessionID: String) -> [QueuedPrompt] {
        queuedPrompts[sessionID] ?? []
    }

    public func send(_ prompt: String) {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let session = selectedSession else { return }

        // If a turn is already in flight on an Agent session, enqueue instead of colliding and failing.
        if session.activeProvider != .interactiveShell, busySessions.contains(session.id) {
            queuedPrompts[session.id, default: []].append(QueuedPrompt(text: text))
            let count = queuedPrompts[session.id]?.count ?? 1
            show(.info, L10n.tr("已加入发送队列（第 \(count) 条）", "Added to send queue (#\(count))"))
            return
        }
        dispatchPrompt(text, for: session)
    }

    /// Withdraws a queued prompt from the session queue and returns its text.
    @discardableResult
    public func withdrawQueuedPrompt(id: UUID, in sessionID: String) -> String? {
        guard var list = queuedPrompts[sessionID],
              let idx = list.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = list.remove(at: idx)
        queuedPrompts[sessionID] = list.isEmpty ? nil : list
        return removed.text
    }

    /// Updates the text of a queued prompt in place.
    public func updateQueuedPrompt(id: UUID, text newText: String, in sessionID: String) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var list = queuedPrompts[sessionID],
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].text = trimmed
        queuedPrompts[sessionID] = list
    }

    /// Interrupts the currently running turn and immediately executes the chosen queued prompt next.
    public func insertQueuedPromptNow(id: UUID, in sessionID: String) {
        guard let text = withdrawQueuedPrompt(id: id, in: sessionID) else { return }
        insertPromptImmediately(text, in: sessionID)
    }

    /// Interrupts the currently running turn (if any) and runs `prompt` immediately.
    public func insertPromptImmediately(_ prompt: String, in sessionID: String) {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let session = sessions.first(where: { $0.id == sessionID }) else { return }
        guard busySessions.contains(sessionID) else {
            dispatchPrompt(text, for: session)
            return
        }

        // Schedule as highest priority right after the active turn unwinds.
        immediateInsertPrompts[sessionID] = text
        show(.info, L10n.tr("正在中断当前回合以立即插入新提示词…", "Interrupting current turn to run prompt immediately…"))

        if session.activeProvider == .nativeAPI {
            promptTasks.removeValue(forKey: sessionID)?.cancel()
            busySessions.remove(sessionID)
            pendingPrompts.removeValue(forKey: sessionID)
            if let nextText = immediateInsertPrompts.removeValue(forKey: sessionID),
               let current = sessions.first(where: { $0.id == sessionID }) {
                dispatchPrompt(nextText, for: current)
            }
            return
        }

        Task {
            await engine?.controlPlane.cancelActiveTurn(sessionID: sessionID, force: false)
            // Give graceful `session/cancel` up to 2.5s to unwind; if the agent ignores cancel, force-stop and run.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard self.immediateInsertPrompts[sessionID] == text else { return }
            self.immediateInsertPrompts.removeValue(forKey: sessionID)
            self.promptTasks.removeValue(forKey: sessionID)?.cancel()
            self.busySessions.remove(sessionID)
            self.cancelRequestedSessions.remove(sessionID)
            self.streamingText.removeValue(forKey: sessionID)
            self.streamingThought.removeValue(forKey: sessionID)
            self.liveEvents.removeValue(forKey: sessionID)
            await self.engine?.controlPlane.cancelActiveTurn(sessionID: sessionID, force: true)
            if let current = self.sessions.first(where: { $0.id == sessionID }) {
                self.dispatchPrompt(text, for: current)
            }
        }
    }

    private func dispatchPrompt(_ text: String, for session: AgentSession) {
        if let demo {
            pendingPrompts[session.id] = text
            busySessions.insert(session.id)
            demo.respond(to: text, in: session, model: self)
            return
        }
        guard let cp = engine?.controlPlane else { return }
        if session.activeProvider == .nativeAPI {
            pendingPrompts[session.id] = text
            busySessions.insert(session.id)
        } else if session.activeProvider.usesACP {
            busySessions.insert(session.id)
            streamingText[session.id] = ""
            streamingThought[session.id] = ""
            liveEvents[session.id] = []
        } else {
            publishTerminal(for: session, autoPresent: false)
        }
        let sid = session.id
        promptTasks[sid]?.cancel()
        promptTasks[sid] = Task {
            var shouldDrain = true
            defer {
                promptTasks.removeValue(forKey: sid)
                pendingPrompts[sid] = nil
                busySessions.remove(sid)
                cancelRequestedSessions.remove(sid)
                streamingText.removeValue(forKey: sid)
                streamingThought.removeValue(forKey: sid)
                liveEvents.removeValue(forKey: sid)
                if shouldDrain, !Task.isCancelled,
                   let current = self.sessions.first(where: { $0.id == sid }) {
                    if let urgent = self.immediateInsertPrompts.removeValue(forKey: sid) {
                        self.dispatchPrompt(urgent, for: current)
                    } else if var q = self.queuedPrompts[sid], !q.isEmpty {
                        let next = q.removeFirst()
                        self.queuedPrompts[sid] = q.isEmpty ? nil : q
                        self.dispatchPrompt(next.text, for: current)
                    }
                }
            }
            do {
                let updated = try await cp.sendUserPrompt(text, to: sid)
                if !Task.isCancelled, sessions.contains(where: { $0.id == sid }) {
                    upsert(updated)
                }
            } catch ControlPlaneError.nativeConfigMissing {
                shouldDrain = false
                show(.warning, L10n.tr("请先在 设置 → Native API 中配置模型与 API Key", "Configure model & API key in Settings → Native API first"))
            } catch {
                if Task.isCancelled {
                    shouldDrain = false
                } else if sessions.contains(where: { $0.id == sid }) {
                    // Only surface error if not an intentional immediate-insert cancel.
                    if immediateInsertPrompts[sid] == nil {
                        show(.error, L10n.tr("发送失败：\(error.localizedDescription)", "Send failed: \(error.localizedDescription)"))
                    }
                }
            }
        }
    }

    public func effectiveRuntimeMode(for session: AgentSession?) -> AgentRuntimeMode {
        session?.runtimeMode ?? defaultRuntimeMode
    }

    /// Live-updates the t3code-style permission mode of an active session without restarting the CLI.
    public func updateSessionRuntimeMode(sessionID: String, mode: AgentRuntimeMode) async {
        if demo != nil {
            if var s = sessions.first(where: { $0.id == sessionID }) {
                s.runtimeMode = mode
                upsert(s)
            }
            show(.info, L10n.tr("权限已切换为：\(mode.shortLabel)", "Permissions switched to: \(mode.shortLabel)"))
            return
        }
        guard let cp = engine?.controlPlane else { return }
        do {
            let updated = try await cp.updateRuntimeMode(sessionID, mode: mode)
            upsert(updated)
            show(.success, L10n.tr("权限已切换为：\(mode.shortLabel)", "Permissions switched to: \(mode.shortLabel)"))
        } catch {
            show(.error, L10n.tr("切换权限失败：\(error.localizedDescription)", "Failed to change permissions: \(error.localizedDescription)"))
        }
    }

    public func updateModelSettings(sessionID: String, modelID: String, effort: String) async {
        let m = modelID.trimmingCharacters(in: .whitespaces)
        if demo != nil {
            if var s = sessions.first(where: { $0.id == sessionID }) {
                s.activeModelID = m.isEmpty ? nil : m
                s.reasoningEffort = effort.isEmpty ? nil : effort
                upsert(s)
            }
            return
        }
        guard let cp = engine?.controlPlane else { return }
        do {
            let s = try await cp.updateModelSettings(sessionID, modelID: m, reasoningEffort: effort)
            upsert(s)
            show(.success, L10n.tr("已切换为 \(s.modelSummary)", "Switched to \(s.modelSummary)"))
        } catch {
            show(.error, L10n.tr("切换模型失败：\(error.localizedDescription)", "Failed to switch model: \(error.localizedDescription)"))
        }
    }

    public func interrupt() {
        guard let s = selectedSession, s.activeProvider != .nativeAPI else { return }
        let alreadyRequested = cancelRequestedSessions.contains(s.id)
        if alreadyRequested {
            cancelRequestedSessions.remove(s.id)
            promptTasks.removeValue(forKey: s.id)?.cancel()
            pendingPrompts.removeValue(forKey: s.id)
            busySessions.remove(s.id)
            streamingText.removeValue(forKey: s.id)
            streamingThought.removeValue(forKey: s.id)
            liveEvents.removeValue(forKey: s.id)
            show(.warning, L10n.tr("正在强制终止 \(s.activeProvider.shortName) 进程树…", "Force-terminating \(s.activeProvider.shortName) process tree…"))
            Task {
                await engine?.controlPlane.cancelActiveTurn(sessionID: s.id, force: true)
            }
            return
        }
        cancelRequestedSessions.insert(s.id)
        show(.info, L10n.tr("已发送中断请求（若未停止，再点一次强制终止）", "Interrupt sent (tap again to force kill)"))
        Task {
            if let cp = engine?.controlPlane {
                await cp.cancelActiveTurn(sessionID: s.id, force: false)
            } else {
                try? await engine?.sendTerminalInput(Data([0x03]))
            }
        }
    }

    public func handoff(sessionID: String, to provider: AgentProviderKind, model: String?, note: String?) async {
        if let demo {
            if let s = sessions.first(where: { $0.id == sessionID }) {
                upsert(demo.handoff(session: s, to: provider, model: model, note: note))
            }
            show(.info, L10n.tr("已移交至 \(provider.shortName)", "Handed off to \(provider.shortName)"))
            return
        }
        guard let cp = engine?.controlPlane else { return }
        do {
            let (s, _) = try await cp.handoffSession(sessionID, to: provider, targetModelID: model, note: note)
            upsert(s)
        } catch {
            show(.error, L10n.tr("移交失败：\(error.localizedDescription)", "Handoff failed: \(error.localizedDescription)"))
        }
    }

    public func close(sessionID: String, removeWorktree: Bool) async {
        promptTasks.removeValue(forKey: sessionID)?.cancel()
        pendingPrompts.removeValue(forKey: sessionID)
        queuedPrompts.removeValue(forKey: sessionID)
        immediateInsertPrompts.removeValue(forKey: sessionID)
        busySessions.remove(sessionID)
        cancelRequestedSessions.remove(sessionID)
        streamingText.removeValue(forKey: sessionID)
        streamingThought.removeValue(forKey: sessionID)
        activePlan.removeValue(forKey: sessionID)
        liveEvents.removeValue(forKey: sessionID)
        acpModels.removeValue(forKey: sessionID)
        acpEfforts.removeValue(forKey: sessionID)
        if demo != nil {
            sessions.removeAll { $0.id == sessionID }
        } else {
            do { try await engine?.controlPlane.closeSession(sessionID, removeWorktree: removeWorktree) }
            catch { show(.error, L10n.tr("关闭失败：\(error.localizedDescription)", "Close failed: \(error.localizedDescription)")) }
            sessions.removeAll { $0.id == sessionID }
        }
        if selectedSessionID == sessionID { selectedSessionID = sessions.first?.id }
    }

    public func refreshDiff(sessionID: String, autoPresent: Bool) async {
        let diffs: [FileDiff]
        if let demo { diffs = demo.diffs } else {
            guard let cp = engine?.controlPlane else { return }
            do { diffs = try await cp.diffForSession(sessionID) } catch {
                show(.error, L10n.tr("读取 diff 失败：\(error.localizedDescription)", "Failed to read diff: \(error.localizedDescription)"))
                return
            }
        }
        guard !diffs.isEmpty else {
            if !autoPresent { show(.info, L10n.tr("工作区没有改动", "No workspace changes")) }
            return
        }
        let add = diffs.reduce(0) { $0 + $1.additions }
        let del = diffs.reduce(0) { $0 + $1.deletions }
        media.publish(MediaItem(kind: .diff(diffs), title: "\(diffs.count) files changed",
                                subtitle: "+\(add) −\(del)", sessionID: sessionID), autoPresent: true)

        // Newly added images in the worktree pop up as image media.
        if let session = sessions.first(where: { $0.id == sessionID }) {
            let exts: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp"]
            for d in diffs where d.status == .added && exts.contains((d.newPath as NSString).pathExtension.lowercased()) {
                let url = URL(fileURLWithPath: session.worktreePath).appendingPathComponent(d.newPath)
                media.publish(MediaItem(kind: .image(url), title: (d.newPath as NSString).lastPathComponent,
                                        subtitle: d.newPath, sessionID: sessionID), autoPresent: autoPresent)
            }
        }
    }

    public func publishTerminal(for session: AgentSession, autoPresent: Bool = true) {
        let exists = media.items.contains { $0.kind == .terminal }
        media.publish(MediaItem(kind: .terminal, title: "terminal",
                                subtitle: "\(session.activeProvider.guestCommand) · \(session.guestWorktreePath)",
                                sessionID: nil), autoPresent: autoPresent && !exists)
    }

    public func openPreview(_ rule: PortForwardRule) {
        guard let url = rule.localURL else { return }
        let item = MediaItem(kind: .webPreview(url), title: "localhost:\(rule.guestPort)", subtitle: url.absoluteString, sessionID: nil)
        media.publish(item, autoPresent: false)
        if let stored = media.items.first(where: { $0.dedupeKey == item.dedupeKey }) { media.open(stored) }
    }

    public func forwardPort(_ guestPort: UInt16) async {
        guard let engine else {
            demo?.addPort(guestPort, model: self)
            return
        }
        do {
            let rule = try await engine.vmManager.portForwarder.forward(guestPort: guestPort, preferredHostPort: guestPort, purpose: .manual)
            portRules.append(rule)
            openPreview(rule)
        } catch {
            show(.error, L10n.tr("端口转发失败：\(error.localizedDescription)", "Port forward failed: \(error.localizedDescription)"))
        }
    }

    public func sendTerminalInput(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        if isDemo {
            terminal.append(text: "$ " + text)
            guestTerminal.feed(text: text.replacingOccurrences(of: "\n", with: "\r\n"))
            return
        }
        Task { try? await engine?.sendTerminalInput(data) }
    }

    // MARK: Approvals

    public func resolve(_ approval: PendingApproval, approved: Bool, rememberForSession: Bool = false) {
        if demo != nil {
            withAnimation(.snappy) { approvals.removeAll { $0.id == approval.id } }
            let msg = approved
                ? (rememberForSession
                    ? L10n.tr("本会话始终允许：\(approval.actionType)", "Always allowed in session: \(approval.actionType)")
                    : L10n.tr("已允许：\(approval.command ?? approval.actionType)", "Allowed: \(approval.command ?? approval.actionType)"))
                : L10n.tr("已拒绝", "Denied")
            show(approved ? .success : .warning, msg)
            return
        }
        Task {
            _ = await engine?.controlPlane.approvals.resolve(
                requestID: approval.id,
                approved: approved,
                rememberForSession: rememberForSession,
                reason: approved ? (rememberForSession ? "Approved for session in app" : "Approved in app") : "Denied in app"
            )
        }
    }

    // MARK: Settings

    public func assessBudget(limit: Int) async -> MemoryBudgetAssessment {
        if let engine { return await engine.controlPlane.scheduler.assessMemoryBudget(forLimit: limit) }
        return await DemoScript.scheduler.assessMemoryBudget(forLimit: limit)
    }

    public func applyMaxActive(_ limit: Int) async {
        let normalized = HarnessScheduler.normalizeLimit(limit)
        maxActiveHarnesses = normalized
        UserDefaults.standard.set(normalized, forKey: "mc.maxActive")
        if let engine {
            let result = await engine.controlPlane.scheduler.updateMaxActiveHarnesses(normalized)
            if let msg = result.warningMessage { show(result.warningLevel == .danger ? .error : .warning, msg) }
            else {
                show(.info, HarnessScheduler.isUnrestricted(normalized)
                     ? L10n.tr("最大并发 CLI 已设为不限制 (Unrestricted)", "Max active CLIs set to Unrestricted")
                     : L10n.tr("最大并发 CLI 已设为 \(normalized)", "Max active CLIs set to \(normalized)"))
            }
        } else {
            _ = await DemoScript.scheduler.updateMaxActiveHarnesses(normalized)
            show(.info, HarnessScheduler.isUnrestricted(normalized)
                 ? L10n.tr("最大并发 CLI 已设为不限制 (Unrestricted)", "Max active CLIs set to Unrestricted")
                 : L10n.tr("最大并发 CLI 已设为 \(normalized)", "Max active CLIs set to \(normalized)"))
        }
    }

    private static func loadMaxActiveHarnesses(from defaults: UserDefaults) -> Int {
        guard defaults.object(forKey: "mc.maxActive") != nil else {
            return HarnessScheduler.defaultMaxActiveHarnesses
        }
        return HarnessScheduler.normalizeLimit(defaults.integer(forKey: "mc.maxActive"))
    }

    public func setPolicy(_ p: SecurityPolicyLevel) {
        setDefaultRuntimeMode(p.runtimeMode)
    }

    public func setDefaultRuntimeMode(_ mode: AgentRuntimeMode) {
        defaultRuntimeMode = mode
        policy = mode.legacyPolicyLevel
        UserDefaults.standard.set(mode.rawValue, forKey: "mc.runtimeMode")
        UserDefaults.standard.set(policy.rawValue, forKey: "mc.policy")
        Task { await engine?.controlPlane.approvals.setDefaultRuntimeMode(mode) }
    }

    public func saveNativeConfig(_ cfg: NativeAgentConfig) {
        nativeConfig = cfg
        NativeConfigStore.save(cfg)
        Task { await engine?.controlPlane.setDefaultNativeConfig(cfg) }
        show(.success, L10n.tr("Native API 配置已保存", "Native API settings saved"))
    }

    public func refreshDataDisk() async {
        guard let engine else { return }
        let st = await engine.inspectDataDisk()
        dataDisk = st
        if st.hostLogicalMB > 0 {
            let gb = max(VMConfiguration.minDataDiskSizeGB, st.virtualCapacityGB)
            if gb > dataDiskSizeGB {
                dataDiskSizeGB = gb
                UserDefaults.standard.set(gb, forKey: "mc.dataDiskSizeGB")
            }
        }
    }

    public func expandDataDisk(toGB newSizeGB: Int) async {
        guard let engine else { show(.info, L10n.tr("演示模式下无数据盘", "No data disk in Demo mode")); return }
        dataDiskBusy = true
        defer { dataDiskBusy = false }
        do {
            let st = try await engine.expandDataDisk(toGB: newSizeGB)
            dataDisk = st
            dataDiskSizeGB = newSizeGB
            UserDefaults.standard.set(newSizeGB, forKey: "mc.dataDiskSizeGB")
            show(.success, L10n.tr("数据盘已在线扩容至 \(newSizeGB) GB（稀疏按需占用）", "Data disk expanded online to \(newSizeGB) GB (sparse)"))
        } catch {
            show(.error, error.localizedDescription)
        }
    }

    public func cleanDataDiskCaches() async {
        guard let engine else { show(.info, L10n.tr("演示模式下无数据盘", "No data disk in Demo mode")); return }
        dataDiskBusy = true
        defer { dataDiskBusy = false }
        do {
            let before = dataDisk?.hostAllocatedMB ?? 0
            let st = try await engine.cleanDataDiskCachesAndTrim()
            dataDisk = st
            let freed = max(0, before - st.hostAllocatedMB)
            show(.success, freed > 0
                 ? L10n.tr("已清理缓存并回收约 \(freed) MB 空间", "Cleared caches and reclaimed ~\(freed) MB")
                 : L10n.tr("已清理缓存并完成 fstrim 空间回收", "Cleared caches and ran fstrim"))
        } catch {
            show(.error, L10n.tr("清理缓存失败：\(error.localizedDescription)", "Cache clean failed: \(error.localizedDescription)"))
        }
    }

    public func resetSandbox(alsoResetDataDisk: Bool = false) async {
        guard let engine else { show(.info, L10n.tr("演示模式下无沙盒", "No sandbox in Demo mode")); return }
        do {
            try await engine.vmManager.resetSandboxOverlay(alsoResetDataDisk: alsoResetDataDisk)
            if alsoResetDataDisk {
                show(.success, L10n.tr("系统层与数据盘已全部重置（Workspaces 代码未受影响），请重启 App", "System & data disk reset (Workspaces untouched). Please restart the app."))
            } else {
                show(.success, L10n.tr("系统层已重置（已装 CLI、登录态与 Workspaces 均保留），请重启 App", "System layer reset (CLIs, logins & Workspaces preserved). Please restart the app."))
            }
        } catch {
            show(.error, L10n.tr("重置失败：\(error.localizedDescription)", "Reset failed: \(error.localizedDescription)"))
        }
    }

    // MARK: Harness install / login

    public func harness(_ kind: AgentProviderKind) -> HarnessStatus {
        harnessStatus[kind] ?? HarnessStatus()
    }

    private func handleHarness(_ event: HarnessEvent) {
        switch event {
        case .status(let kind, let status):
            harnessStatus[kind] = status
        case .login(let login):
            let wasActive = harnessLogin?.isActive == true
            harnessLogin = login
            if wasActive, let login, !login.isActive {
                bridge?.cancelBrowserSession()
                switch login.phase {
                case .succeeded(let detail): show(.success, L10n.tr("\(login.kind.shortName) 已登录：\(detail)", "\(login.kind.shortName) signed in: \(detail)"))
                case .failed(let why): show(.error, L10n.tr("\(login.kind.shortName) 登录失败：\(why)", "\(login.kind.shortName) sign-in failed: \(why)"))
                default: break
                }
            }
        case .operationFinished(let kind, let op, let ok, let detail):
            let verb = op == "install" ? L10n.tr("安装", "install") : L10n.tr("卸载", "uninstall")
            show(ok ? .success : .error,
                 ok ? L10n.tr("\(kind.shortName) \(verb)完成", "\(kind.shortName) \(verb) complete")
                    : L10n.tr("\(kind.shortName) \(verb)失败：\(detail)", "\(kind.shortName) \(verb) failed: \(detail)"))
        case .openURLRequest(let url, _):
            pendingOpenURL = url
        }
    }

    public func refreshHarnesses() {
        guard let engine else { return }
        Task { await engine.harnesses.refresh() }
        Task { self.dataDisk = await engine.inspectDataDisk() }
    }

    public func installHarness(_ kind: AgentProviderKind) {
        runHarness { try await $0.install(kind) }
    }

    /// Imports a prebuilt `.tar.gz` bundle selected via Files app and installs it offline into the VM.
    public func importHarnessArchive(_ kind: AgentProviderKind, fileURL: URL) {
        guard let engine else { show(.info, L10n.tr("演示模式下无法导入压缩包", "Cannot import archives in Demo mode")); return }
        show(.info, L10n.tr("正在读取 \(fileURL.lastPathComponent) 并导入到虚拟机…", "Reading \(fileURL.lastPathComponent) and importing into VM…"))
        Task {
            do {
                try await engine.installHarnessFromLocalArchive(kind, hostArchiveURL: fileURL)
            } catch {
                await MainActor.run { self.show(.error, L10n.tr("导入失败：\(error.localizedDescription)", "Import failed: \(error.localizedDescription)")) }
            }
        }
    }

    public func uninstallHarness(_ kind: AgentProviderKind) {
        runHarness { try await $0.uninstall(kind) }
    }

    public func startHarnessLogin(_ kind: AgentProviderKind, method: HarnessLoginMethod) {
        runHarness { try await $0.startLogin(kind, method: method) }
    }

    public func cancelHarnessLogin() {
        bridge?.cancelBrowserSession()
        guard let engine else { return }
        Task { await engine.harnesses.cancelLogin() }
    }

    public func dismissHarnessLogin() {
        guard let engine else { return }
        Task { await engine.harnesses.clearLogin() }
    }

    /// Types text the user entered (an authorization code) into the running login.
    public func submitHarnessLoginInput(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        runHarness { try await $0.submitLoginInput(value) }
    }

    public func saveHarnessKey(_ kind: AgentProviderKind, key: String?) {
        runHarness { mgr in
            try await mgr.setAPIKey(key, for: kind)
            await MainActor.run {
                self.show(.success, (key ?? "").isEmpty
                          ? L10n.tr("已清除 API Key", "API key cleared")
                          : L10n.tr("API Key 已保存到钥匙串", "API key saved to Keychain"))
            }
        }
    }

    @discardableResult
    public func saveHarnessRelay(_ kind: AgentProviderKind, config: HarnessRelayConfig, apiKey: String?) async -> Bool {
        guard let engine else {
            show(.info, L10n.tr("演示模式下没有虚拟机，无法写入中转站配置", "No VM in Demo mode; cannot write relay config"))
            return false
        }
        do {
            let resolved = try await engine.harnesses.applyRelay(config, apiKey: apiKey, for: kind)
            let count = harness(kind).relay?.discoveredModels.count ?? resolved.models.count
            let countNote = count > 0 ? L10n.tr(" · 已获取 \(count) 个模型", " · \(count) models") : ""
            show(.success, L10n.tr(
                "\(kind.shortName) 已启用中转站：\(resolved.displayHost)（\(resolved.effectiveProtocol.shortTag)\(countNote)）",
                "\(kind.shortName) relay enabled: \(resolved.displayHost) (\(resolved.effectiveProtocol.shortTag)\(countNote))"
            ))
            return true
        } catch {
            show(.error, error.localizedDescription)
            return false
        }
    }

    /// All models discovered from the active relay for `kind` (no artificial cap).
    public func relayModels(for kind: AgentProviderKind) -> [ACPSelectChoice] {
        let st = harness(kind)
        guard st.isRelayActive, let list = st.relay?.discoveredModels, !list.isEmpty else { return [] }
        return list.map { id in
            let value = kind == .openCode && !id.contains("/") ? "mobilecode-relay/\(id)" : id
            return ACPSelectChoice(value: value, name: id)
        }
    }

    @discardableResult
    public func refreshHarnessRelayModels(_ kind: AgentProviderKind, silent: Bool = false) async -> [String] {
        guard let engine else { return [] }
        do {
            let models = try await engine.harnesses.refreshRelayModels(for: kind)
            if !silent {
                if models.isEmpty {
                    show(.warning, L10n.tr("未从中转站获取到模型列表（接口可能未开放 /v1/models）", "No models returned by relay (/v1/models may not be exposed)"))
                } else {
                    show(.success, L10n.tr("已从中转站获取 \(models.count) 个模型", "Fetched \(models.count) models from relay"))
                }
            }
            return models
        } catch {
            if !silent {
                show(.error, error.localizedDescription)
            }
            return []
        }
    }

    @discardableResult
    public func disableHarnessRelay(_ kind: AgentProviderKind, clearSavedConfig: Bool = false) async -> Bool {
        guard let engine else {
            show(.info, L10n.tr("演示模式下没有虚拟机，无法修改中转站配置", "No VM in Demo mode; cannot change relay config"))
            return false
        }
        do {
            try await engine.harnesses.disableRelay(for: kind, clearSavedConfig: clearSavedConfig)
            show(.info, L10n.tr("\(kind.shortName) 已停用中转站，已恢复默认配置", "\(kind.shortName) relay disabled; default config restored"))
            return true
        } catch {
            show(.error, error.localizedDescription)
            return false
        }
    }

    public func logoutHarness(_ kind: AgentProviderKind) {
        runHarness { await $0.logout(kind) }
    }

    /// Opens an authorization page in the system authentication browser. The user signs in there;
    /// the guest CLI receives the result through its loopback callback or a pasted code.
    public func openAuthURL(_ url: URL) {
        guard let bridge else { UIApplication.shared.open(url); return }
        bridge.beginBrowserSession(url)
    }

    private func runHarness(_ op: @escaping @Sendable (HarnessManager) async throws -> Void) {
        guard let engine else { show(.info, L10n.tr("演示模式下没有虚拟机，无法安装或登录 harness", "No VM in Demo mode; cannot install or sign in to harnesses")); return }
        let mgr = engine.harnesses
        Task {
            do { try await op(mgr) }
            catch { show(.error, error.localizedDescription) }
        }
    }

    // MARK: Helpers

    public func show(_ kind: Banner.Kind, _ text: String) {
        withAnimation(.snappy) { banner = Banner(kind: kind, text: text) }
        let id = banner?.id
        Task {
            try? await Task.sleep(for: .seconds(3.5))
            if banner?.id == id { withAnimation(.snappy) { banner = nil } }
        }
    }

    /// Mirrors new lines of the guest serial console (and QEMU errors) into the boot log while booting.
    private func tailGuestConsole(in dir: URL) {
        consoleTail?.cancel()
        consoleTail = Task { [weak self] in
            var offsets: [String: UInt64] = [:]
            while !Task.isCancelled {
                for name in ["qemu.log", "console.log"] {
                    let url = dir.appendingPathComponent(name)
                    guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
                    let start = offsets[name] ?? 0
                    try? handle.seek(toOffset: start)
                    let data = (try? handle.readToEnd()) ?? Data()
                    try? handle.close()
                    guard let text = String(data: data, encoding: .utf8), let cut = text.lastIndex(of: "\n") else { continue }
                    let complete = text[..<cut]
                    offsets[name] = start + UInt64(complete.utf8.count + 1)
                    let prefix = name == "qemu.log" ? "qemu› " : "› "
                    for line in complete.split(separator: "\n", omittingEmptySubsequences: true) {
                        self?.log(prefix + line.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                guard let self, self.boot != .ready else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func log(_ line: String) {
        bootLog.append(line)
        if bootLog.count > 800 { bootLog.removeFirst(bootLog.count - 800) }
    }

    static let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.0"

    // MARK: Demo hooks (used by DemoScript)

    func demoSetSessions(_ list: [AgentSession]) { sessions = list }
    func demoUpsert(_ s: AgentSession) { upsert(s) }
    func demoSetApprovals(_ list: [PendingApproval]) { withAnimation(.snappy) { approvals = list } }
    func demoAppendApproval(_ a: PendingApproval) { withAnimation(.snappy) { approvals.append(a) } }
    func demoSetLive(_ list: [LiveEvent], for id: String) { liveEvents[id] = list }
    func demoFinish(_ id: String) { pendingPrompts[id] = nil; busySessions.remove(id); liveEvents[id] = nil }
    func demoSetMemory(_ m: MemoryStatusReport) { memory = m }
    func demoSetPorts(_ r: [PortForwardRule]) { portRules = r }

    private func runDemoBoot() async {
        let script = DemoScript(root: workspaceRoot)
        demo = script
        boot = .checkingJIT
        let lines = [
            "mobilecode \(Self.version) · demo mode (no guest image bundled)",
            "jit: CS_DEBUGGED ✓ (simulated)",
            "jit: TXM RX region 64 MB ready",
            "qemu: booting debian bookworm arm64 · tcg multi-thread · 512 MB",
            "guest: zram 256 MB online · /workspace mounted (virtio-9p)",
            "acp: channel 1 handshake ok · protocol 1.0",
        ]
        for (i, line) in lines.enumerated() {
            log(line)
            if i == 3 { boot = .booting }
            try? await Task.sleep(for: .milliseconds(220))
        }
        script.seed(into: self)
        boot = .ready
        await runAutoplayIfRequested()
    }

    /// Demo-only scripted interactions for on-device UI verification without touching the screen, e.g.
    /// `devicectl device process launch … -MCAutoplay prompt,fullscreen`. Steps: `prompt` (run a turn that
    /// produces diff + preview + image media), `fullscreen` (open the popped card), `palette`, `new`.
    private func runAutoplayIfRequested() async {
        guard isDemo, let raw = UserDefaults.standard.string(forKey: "MCAutoplay") else { return }
        for step in raw.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            try? await Task.sleep(for: .seconds(1))
            switch step {
            case "prompt":
                send("夜间模式下 logo 也会闪，修一下，然后给我预览和截图")
                while let id = selectedSessionID, busySessions.contains(id) { try? await Task.sleep(for: .milliseconds(200)) }
                try? await Task.sleep(for: .milliseconds(800))
            case "fullscreen":
                if let card = media.cardItem { media.open(card) }
            case "session2":
                if sessions.count > 1 { select(sessions[1].id) }
            default:
                break
            }
        }
    }
}

extension BootPhase {
    var isRetryable: Bool {
        if case .failed = self { return true }
        if case .needsJIT = self { return true }
        return false
    }
}

public extension AgentProviderKind {
    var shortName: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        case .openCode: return "opencode"
        case .antigravity: return "agy"
        case .deepSeekHarness: return "dsh"
        case .nativeAPI: return "native"
        case .interactiveShell: return "shell"
        }
    }

    var symbol: String {
        switch self {
        case .claudeCode: return "asterisk"
        case .codex: return "circle.hexagongrid"
        case .openCode: return "chevron.left.forwardslash.chevron.right"
        case .antigravity: return "arrow.up.circle"
        case .deepSeekHarness: return "water.waves"
        case .nativeAPI: return "bolt"
        case .interactiveShell: return "terminal"
        }
    }

    func tint(_ theme: Theme) -> Color {
        switch self {
        case .claudeCode: return theme.accent
        case .codex: return theme.success
        case .openCode: return theme.primary
        case .antigravity: return theme.info
        case .deepSeekHarness: return theme.warning
        case .nativeAPI: return theme.secondary
        case .interactiveShell: return theme.muted
        }
    }

    var suggestedModels: [String] {
        switch self {
        case .claudeCode: return ["opus", "sonnet", "haiku", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
        case .codex: return ["gpt-5-codex", "gpt-5"]
        case .openCode: return ["anthropic/claude-sonnet-5-5", "google/gemini-2.5-pro", "openai/gpt-5"]
        case .antigravity: return ["Gemini 4 Neon", "Gemini 4 Hydrogen", "Gemini 4 Carbon", "Gemini 4 Argon",
                                   "Gemini 3.8 Flash", "Gemini 3.1 Pro"]
        case .deepSeekHarness: return ["deepseek-v4-pro", "deepseek-flash", "deepseek-reasoner", "deepseek-chat"]
        case .nativeAPI: return ["deepseek/deepseek-chat", "google/gemini-2.5-pro", "qwen/qwen3-coder"]
        case .interactiveShell: return []
        }
    }

    var modelFooter: String {
        switch self {
        case .claudeCode: return L10n.tr("传给 claude --model / --effort。可填别名（opus、sonnet）或完整模型 ID。",
                                         "Passed to claude --model / --effort. Accepts aliases (opus, sonnet) or full model IDs.")
        case .codex: return L10n.tr("传给 codex -m 与 -c model_reasoning_effort。",
                                    "Passed to codex -m and -c model_reasoning_effort.")
        case .antigravity: return L10n.tr("传给 agy --model / --effort，名称需与 agy 内 /model 列表一致。",
                                          "Passed to agy --model / --effort; name must match agy's /model list.")
        case .openCode: return L10n.tr("传给 opencode --model（provider/model）。",
                                       "Passed to opencode --model (provider/model).")
        case .deepSeekHarness: return L10n.tr("经由 dsh --profile acp（session/set_config_option）实时切换模型与推理强度；连接后会自动同步 ~/.dsh 配置的模型列表。",
                                              "Live-switches model and reasoning effort via dsh --profile acp (session/set_config_option); automatically syncs ~/.dsh models once connected.")
        default: return ""
        }
    }
}

public extension AgentRuntimeMode {
    /// Mirrors `t3code/apps/web/src/components/chat/runtimeModeConfig.ts`.
    var shortLabel: String {
        switch self {
        case .approvalRequired: return L10n.tr("受控审批", "Supervised")
        case .autoAcceptEdits: return L10n.tr("自动编辑", "Auto Edits")
        case .auto: return L10n.tr("智能审批", "Auto")
        case .fullAccess: return L10n.tr("完全访问", "Full Access")
        }
    }

    var label: String {
        switch self {
        case .approvalRequired: return L10n.tr("受控审批 (Supervised)", "Supervised (Approval required)")
        case .autoAcceptEdits: return L10n.tr("自动放行编辑 (Auto-accept edits)", "Auto-accept edits")
        case .auto: return L10n.tr("智能审批 (Auto)", "Auto (Smart approval)")
        case .fullAccess: return L10n.tr("完全访问 (Full access)", "Full access")
        }
    }

    var summary: String {
        switch self {
        case .approvalRequired: return L10n.tr("执行命令与修改文件前均询问确认（只读操作自动放行）。",
                                               "Ask before running commands or modifying files (read-only operations auto-allowed).")
        case .autoAcceptEdits: return L10n.tr("工作区内的文件修改自动放行，终端命令与其他操作需确认。",
                                              "Auto-allow file edits inside the workspace; ask before running shell commands.")
        case .auto: return L10n.tr("常规低风险操作与工作区编辑自动放行，高风险命令需确认。",
                                   "Auto-allow low-risk operations and workspace edits; ask for risky commands.")
        case .fullAccess: return L10n.tr("命令与文件修改免确认直接执行（仍拦截根分区破坏等极危命令）。",
                                         "Run commands and file edits without prompting (critical destructive commands are still blocked).")
        }
    }

    var symbol: String {
        switch self {
        case .approvalRequired: return "lock.fill"
        case .autoAcceptEdits: return "pencil.line"
        case .auto: return "checkmark.shield.fill"
        case .fullAccess: return "shield.slash.fill"
        }
    }

    func tint(_ theme: Theme) -> Color {
        switch self {
        case .approvalRequired: return theme.info
        case .autoAcceptEdits: return theme.primary
        case .auto: return theme.success
        case .fullAccess: return theme.warning
        }
    }
}

public extension AgentSession {
    /// "agy · Gemini 4 Neon · high" — model / effort shown in the chat header.
    var modelSummary: String {
        var displayModel = activeModelID ?? L10n.tr("默认模型", "Default model")
        // dsh-acp encodes model values as JSON arrays `["provider","model"]`; show the clean model id.
        if displayModel.hasPrefix("["),
           let data = displayModel.data(using: .utf8),
           let pair = try? JSONDecoder().decode([String].self, from: data),
           let last = pair.last, !last.isEmpty {
            displayModel = last
        }
        var parts = [displayModel]
        if let e = reasoningEffort { parts.append(e) }
        return parts.joined(separator: " · ")
    }
}

public extension String {
    /// Display label for a reasoning-effort level.
    var effortLabel: String {
        switch self {
        case "off": return L10n.tr("off · 关闭", "off")
        case "minimal": return L10n.tr("minimal · 最低", "minimal")
        case "low": return L10n.tr("low · 低", "low")
        case "medium": return L10n.tr("medium · 中", "medium")
        case "high": return L10n.tr("high · 高", "high")
        case "xhigh": return L10n.tr("xhigh · 很高", "xhigh")
        case "max": return L10n.tr("max · 最高", "max")
        default: return self
        }
    }
}

public extension HarnessRuntimeState {
    var label: String {
        switch self {
        case .idle: return "idle"
        case .starting: return "starting"
        case .active: return "active"
        case .frozen: return "frozen"
        case .recycled: return "recycled"
        case .exited: return "exited"
        }
    }

    func tint(_ theme: Theme) -> Color {
        switch self {
        case .active: return theme.success
        case .starting: return theme.warning
        case .frozen: return theme.info
        case .recycled, .idle: return theme.muted
        case .exited: return theme.error
        }
    }
}

public extension ActionRiskLevel {
    func tint(_ theme: Theme) -> Color {
        switch self {
        case .low: return theme.info
        case .medium: return theme.warning
        case .high, .critical: return theme.error
        }
    }
}

public extension SecurityPolicyLevel {
    var label: String {
        switch self {
        case .supervised: return L10n.tr("Supervised · 逐条审批", "Supervised · Ask on every action")
        case .balanced: return L10n.tr("Balanced · 低风险自动放行", "Balanced · Auto-allow low risk")
        case .autoAccept: return L10n.tr("Auto-Accept · 仅拦截灾难性命令", "Auto-Accept · Block critical only")
        }
    }
    var shortLabel: String {
        switch self { case .supervised: return "supervised"; case .balanced: return "balanced"; case .autoAccept: return "auto" }
    }
}
