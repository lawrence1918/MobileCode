import Foundation

public enum ControlPlaneEvent: Equatable, Sendable {
    case sessionCreated(AgentSession)
    case sessionUpdated(AgentSession)
    case sessionRemoved(sessionID: String)
    case harnessEvicted(sessionID: String, policy: EvictionPolicy)
    case providerHandedOff(sessionID: String, from: AgentProviderKind, to: AgentProviderKind)
    case nativeAgentEvent(sessionID: String, event: NativeAgentEvent)
    case acpTurnEvent(sessionID: String, event: ACPTurnEvent)
}

public enum ControlPlaneError: Error, Equatable, Sendable, LocalizedError {
    case sessionNotFound(String)
    case nativeConfigMissing

    public var errorDescription: String? {
        switch self {
        case .sessionNotFound(let id): return "会话不存在：\(id)"
        case .nativeConfigMissing: return "未配置 Native API 模型与密钥"
        }
    }
}

/// Layer 4 t3code-inspired Control Plane:
/// Separates session identity, transcript history, Git worktrees, and approval policy from the
/// underlying execution harness (Claude Code, Codex, OpenCode, Antigravity, DeepSeek via ACP,
/// Native Swift API, or Debian Shell).
/// Supports seamless mid-task handoff across LLM providers on the exact same session & worktree.
public actor AgentControlPlane {
    public let scheduler: HarnessScheduler
    public let worktrees: GitWorktreeManager
    public let approvals: ApprovalGateway
    public let nativeEngine: NativeAgentEngine
    public let acpManager: ACPSessionManager?

    private let bus: GuestBusProtocol
    private let notifications: LocalNotificationDispatcher?
    private let sessionStore: SessionStore?
    private var diagnostics: DiagnosticLog?
    private var sessions: [String: AgentSession] = [:]
    private var hasRestoredSessions = false
    private var pendingHandoffBootstrap: [String: String] = [:]
    private var focusedSessionID: String?
    private var nativeConfigs: [String: NativeAgentConfig] = [:]
    private var defaultNativeConfig: NativeAgentConfig?
    private var eventContinuations: [UUID: AsyncStream<ControlPlaneEvent>.Continuation] = [:]
    private var launchEnvironmentProvider: (@Sendable (AgentProviderKind) async -> [String: String])?

    public init(
        bus: GuestBusProtocol,
        scheduler: HarnessScheduler,
        worktrees: GitWorktreeManager,
        approvals: ApprovalGateway,
        nativeEngine: NativeAgentEngine,
        notifications: LocalNotificationDispatcher? = nil,
        acpManager: ACPSessionManager? = nil,
        diagnostics: DiagnosticLog? = nil,
        sessionStoreURL: URL? = nil
    ) {
        self.bus = bus
        self.scheduler = scheduler
        self.worktrees = worktrees
        self.approvals = approvals
        self.nativeEngine = nativeEngine
        self.notifications = notifications
        self.acpManager = acpManager
        self.diagnostics = diagnostics
        self.sessionStore = sessionStoreURL.map(SessionStore.init(fileURL:))
    }

    public func setDiagnostics(_ log: DiagnosticLog?) {
        self.diagnostics = log
    }

    /// Wire up Channel 1 inbound `approval.request` handling and `process.exited` tracking.
    public func bindToBus() async {
        let approvalGateway = self.approvals
        await bus.setInboundRequestHandler { msg in
            guard msg.method == ACPMethod.approvalRequest,
                  let id = msg.id,
                  let req = try? msg.params?.decode(ApprovalRequestPayload.self) else {
                return RPCMessage(
                    id: msg.id,
                    error: RPCErrorPayload(
                        code: ACPErrorCode.methodNotFound.rawValue,
                        message: "Unsupported host RPC: \(msg.method ?? "nil")"
                    )
                )
            }
            let decision = await approvalGateway.evaluate(req)
            let resultJSON = (try? JSONValue.from(decision)) ?? .object([:])
            return RPCMessage(id: id, result: resultJSON)
        }
    }

    public func eventStream() -> AsyncStream<ControlPlaneEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id: id) }
            }
        }
    }

    /// Extra environment (e.g. API keys from the Keychain) merged into every guest harness launch.
    public func setLaunchEnvironmentProvider(_ provider: (@Sendable (AgentProviderKind) async -> [String: String])?) {
        launchEnvironmentProvider = provider
    }

    public func setDefaultNativeConfig(_ config: NativeAgentConfig) {
        self.defaultNativeConfig = config
    }

    public func allSessions() -> [AgentSession] {
        sessions.values.sorted { $0.lastActiveAt > $1.lastActiveAt }
    }

    public func session(id: String) -> AgentSession? {
        sessions[id]
    }

    /// Persists the currently focused session ID so reopening the app returns to the same session.
    public func setFocusedSession(_ sessionID: String?) {
        guard focusedSessionID != sessionID else { return }
        focusedSessionID = sessionID
        persistSessions()
    }

    /// Loads previously persisted sessions from disk (idempotent), rebasing host paths if the iOS
    /// container UUID changed, normalizing dead guest process states to `.idle`, restoring per-session
    /// permission modes, and priming resume context for ACP sessions that have prior conversation history.
    @discardableResult
    public func restorePersistedSessions() async -> (sessions: [AgentSession], focusedSessionID: String?) {
        if hasRestoredSessions {
            return (allSessions(), focusedSessionID)
        }
        hasRestoredSessions = true
        guard let archive = sessionStore?.load(), !archive.sessions.isEmpty else {
            return (allSessions(), focusedSessionID)
        }

        let fm = FileManager.default
        let workspacesRoot = worktrees.workspacesRootURL.standardizedFileURL

        for var session in archive.sessions {
            // Rebase host paths in case the iOS Data Container UUID changed across reinstalls.
            if !fm.fileExists(atPath: session.worktreePath) {
                let prefix = "/workspace/"
                if session.guestWorktreePath.hasPrefix(prefix) {
                    let rel = String(session.guestWorktreePath.dropFirst(prefix.count))
                    let candidate = workspacesRoot.appendingPathComponent(rel).standardizedFileURL.path
                    if fm.fileExists(atPath: candidate) {
                        session.worktreePath = candidate
                    }
                }
            }
            if !fm.fileExists(atPath: session.repositoryPath) {
                let repoName = URL(fileURLWithPath: session.repositoryPath).lastPathComponent
                let candidate = workspacesRoot.appendingPathComponent(repoName).standardizedFileURL.path
                if !repoName.isEmpty, fm.fileExists(atPath: candidate) {
                    session.repositoryPath = candidate
                }
            }
            // If an isolated worktree was deleted externally, gracefully fall back to the repository root.
            if !fm.fileExists(atPath: session.worktreePath), fm.fileExists(atPath: session.repositoryPath) {
                session.worktreePath = session.repositoryPath
                if let guestPath = try? worktrees.hostPathToGuestPath(session.repositoryPath) {
                    session.guestWorktreePath = guestPath
                }
            }

            // Guest VM processes never survive an app restart; mark them idle until reactivated.
            session.guestPID = nil
            if session.runtimeState == .active || session.runtimeState == .starting || session.runtimeState == .frozen {
                session.runtimeState = .idle
            }

            if let mode = session.runtimeMode {
                await approvals.setRuntimeMode(mode, forSession: session.id)
            }

            // Prime a concise resume summary so the first prompt after restart keeps conversation continuity.
            if session.activeProvider.usesACP, !session.messages.isEmpty {
                pendingHandoffBootstrap[session.id] = Self.buildResumeContext(for: session)
            }

            if sessions[session.id] == nil {
                sessions[session.id] = session
            }
        }

        if let savedFocus = archive.focusedSessionID, sessions[savedFocus] != nil {
            focusedSessionID = savedFocus
        } else if focusedSessionID == nil {
            focusedSessionID = allSessions().first?.id
        }

        persistSessions()
        await diagnostics?.note("cp: restored \(sessions.count) persisted session(s)")
        return (allSessions(), focusedSessionID)
    }

    /// Create a new coding session backed by an isolated Git Worktree (unless `useIsolatedWorktree` is false).
    public func createSession(
        title: String,
        repositoryHostURL: URL,
        provider: AgentProviderKind,
        modelID: String? = nil,
        reasoningEffort: String? = nil,
        runtimeMode: AgentRuntimeMode? = nil,
        useIsolatedWorktree: Bool = true
    ) async throws -> AgentSession {
        let sessionID = "sess-\(UUID().uuidString.prefix(8).lowercased())"

        let wtHostPath: String
        let wtGuestPath: String
        let branch: String

        if useIsolatedWorktree {
            let desc = try await worktrees.createWorktree(forRepository: repositoryHostURL, taskID: sessionID)
            wtHostPath = desc.worktreeHostPath
            wtGuestPath = desc.worktreeGuestPath
            branch = desc.branchName
        } else {
            wtHostPath = repositoryHostURL.standardizedFileURL.path
            wtGuestPath = try worktrees.hostPathToGuestPath(wtHostPath)
            branch = "HEAD"
        }

        let effectiveMode: AgentRuntimeMode
        if let runtimeMode {
            effectiveMode = runtimeMode
        } else {
            effectiveMode = await approvals.defaultRuntimeMode
        }
        await approvals.setRuntimeMode(effectiveMode, forSession: sessionID)

        let session = AgentSession(
            id: sessionID,
            title: title,
            repositoryPath: repositoryHostURL.standardizedFileURL.path,
            worktreePath: wtHostPath,
            guestWorktreePath: wtGuestPath,
            gitBranch: branch,
            activeProvider: provider,
            activeModelID: (modelID?.isEmpty ?? true) ? nil : modelID,
            reasoningEffort: (reasoningEffort?.isEmpty ?? true) ? nil : reasoningEffort,
            runtimeMode: effectiveMode,
            runtimeState: .idle
        )
        sessions[sessionID] = session
        focusedSessionID = sessionID
        emit(.sessionCreated(session))
        return session
    }

    /// Focus and launch/resume the active provider harness for `sessionID`.
    /// Automatically enforces `HarnessScheduler.maxActiveHarnesses` (freezing older CLIs via SIGSTOP).
    public func activateSession(
        _ sessionID: String,
        launchArgs: [String] = [],
        env: [String: String] = [:],
        rows: UInt16 = 32,
        cols: UInt16 = 100
    ) async throws -> AgentSession {
        guard var session = sessions[sessionID] else {
            throw ControlPlaneError.sessionNotFound(sessionID)
        }
        focusedSessionID = sessionID

        if session.activeProvider == .nativeAPI {
            session.runtimeState = .active
            session.lastActiveAt = Date()
            sessions[sessionID] = session
            emit(.sessionUpdated(session))
            return session
        }

        var launchEnv = await launchEnvironmentProvider?(session.activeProvider) ?? [:]
        launchEnv.merge(env) { _, explicit in explicit }

        // ACP path (t3code-style structured protocol driving Claude / Codex / Antigravity / OpenCode / dsh).
        if session.activeProvider.usesACP, let acpManager {
            let (wasFrozen, evictedIDs) = await scheduler.prepareACPSlot(
                sessionID: sessionID,
                provider: session.activeProvider
            )
            await applyEvictions(evictedIDs)

            if wasFrozen, await acpManager.client(for: sessionID) != nil {
                try await acpManager.resumeSession(sessionID)
                let pid = await acpManager.client(for: sessionID)?.guestPID
                let slot = await scheduler.markACPActive(sessionID: sessionID, provider: session.activeProvider, pid: pid)
                session.runtimeState = slot.state
                session.guestPID = slot.pid
                session.lastActiveAt = Date()
                sessions[sessionID] = session
                emit(.sessionUpdated(session))
                return session
            }

            let (pid, setup) = try await acpManager.startSession(session, launchArgs: launchArgs, env: launchEnv)
            let slot = await scheduler.markACPActive(sessionID: sessionID, provider: session.activeProvider, pid: pid)
            session.runtimeState = slot.state
            session.guestPID = slot.pid
            session.lastActiveAt = Date()
            sessions[sessionID] = session
            emit(.sessionUpdated(session))
            if !setup.configOptions.isEmpty {
                emit(.acpTurnEvent(sessionID: sessionID, event: .configOptionsUpdated(setup.configOptions)))
            }
            return session
        }

        // Legacy PTY path (Debian Shell, or unit tests without an ACPSessionManager).
        let (slot, evictedIDs) = try await scheduler.activateHarness(
            sessionID: sessionID,
            provider: session.activeProvider,
            args: session.activeProvider.modelArgs(model: session.activeModelID, effort: session.reasoningEffort) + launchArgs,
            guestCwd: session.guestWorktreePath,
            env: launchEnv,
            rows: rows,
            cols: cols
        )

        await applyEvictions(evictedIDs)

        session.runtimeState = slot.state
        session.guestPID = slot.pid
        session.lastActiveAt = Date()
        sessions[sessionID] = session
        emit(.sessionUpdated(session))
        return session
    }

    private func applyEvictions(_ evictedIDs: [String]) async {
        guard !evictedIDs.isEmpty else { return }
        let policy = await scheduler.evictionPolicy
        for evictedID in evictedIDs {
            if var evictedSession = sessions[evictedID] {
                evictedSession.runtimeState = (policy == .freezeSIGSTOP) ? .frozen : .recycled
                if policy == .gracefulRecycle { evictedSession.guestPID = nil }
                sessions[evictedID] = evictedSession
                emit(.sessionUpdated(evictedSession))
                emit(.harnessEvicted(sessionID: evictedID, policy: policy))
            }
        }
    }

    /// Seamlessly hand off an active session from its current LLM/CLI provider to another provider
    /// (e.g., Codex/ChatGPT -> Claude Code -> Gemini/OpenCode -> Native Swift API) while keeping the
    /// exact same session ID, canonical transcript, and Git worktree!
    public func handoffSession(
        _ sessionID: String,
        to targetProvider: AgentProviderKind,
        targetModelID: String? = nil,
        note: String? = nil,
        rows: UInt16 = 32,
        cols: UInt16 = 100
    ) async throws -> (session: AgentSession, packet: HandoffContextPacket) {
        guard var session = sessions[sessionID] else {
            throw ControlPlaneError.sessionNotFound(sessionID)
        }

        let previousProvider = session.activeProvider

        // 1. Gracefully stop previous guest CLI process if running/frozen (keeping files & transcript intact)
        if previousProvider.requiresGuestHarnessProcess || previousProvider == .interactiveShell {
            try? await scheduler.recycleSession(sessionID)
        }

        // 2. Capture live zero-copy diff from the shared worktree
        let diffs = (try? await worktrees.diffWorktree(atHostPath: session.worktreePath)) ?? []

        // 3. Build canonical handoff context packet
        let packet = ProviderHandoffCoordinator.buildHandoffPacket(
            session: session,
            targetProvider: targetProvider,
            targetModelID: targetModelID,
            currentDiffs: diffs,
            userHandoffNote: note
        )

        // 4. Persist handoff prompt file inside worktree `.mobilecode-handoff.md` (zero-copy readable by guest CLI)
        let handoffHostURL = URL(fileURLWithPath: session.worktreePath)
            .appendingPathComponent(".mobilecode-handoff.md")
        try? packet.renderedBootstrapPrompt.write(to: handoffHostURL, atomically: true, encoding: .utf8)
        let handoffGuestPath = "\(session.guestWorktreePath)/.mobilecode-handoff.md"

        // 5. Record handoff in session timeline & switch active provider
        let record = ProviderHandoffRecord(
            fromProvider: previousProvider,
            toProvider: targetProvider,
            targetModelID: targetModelID,
            reason: note,
            handoffSummary: "Handed off from \(previousProvider.rawValue) to \(targetProvider.rawValue) with \(diffs.count) modified file(s)"
        )
        session.handoffHistory.append(record)
        session.messages.append(CanonicalMessage(
            role: .system,
            provider: targetProvider,
            modelID: targetModelID,
            content: packet.renderedBootstrapPrompt
        ))
        session.activeProvider = targetProvider
        session.activeModelID = targetModelID
        if let e = session.reasoningEffort, !targetProvider.supportedEfforts.contains(e) { session.reasoningEffort = nil }
        session.guestPID = nil
        session.runtimeState = .idle
        session.lastActiveAt = Date()
        sessions[sessionID] = session

        emit(.providerHandedOff(sessionID: sessionID, from: previousProvider, to: targetProvider))
        emit(.sessionUpdated(session))

        // 6. Launch target provider immediately if it is a guest CLI
        if targetProvider.requiresGuestHarnessProcess || targetProvider == .interactiveShell {
            if targetProvider.usesACP && acpManager != nil {
                // Next ACP turn will carry the handoff bootstrap context into the fresh provider session.
                pendingHandoffBootstrap[sessionID] = packet.renderedBootstrapPrompt
            }
            let spec = ProviderHandoffCoordinator.launchSpec(
                for: packet,
                handoffPromptFileGuestPath: handoffGuestPath
            )
            session = try await activateSession(
                sessionID,
                launchArgs: spec.args,
                env: spec.env,
                rows: rows,
                cols: cols
            )
        } else {
            session.runtimeState = .active
            sessions[sessionID] = session
            emit(.sessionUpdated(session))
        }

        return (session, packet)
    }

    /// Send a user prompt to a session:
    /// - For `.nativeAPI`, runs the Zero-Container-Overhead Swift Native Agent loop (no Node.js in VM!).
    /// - For ACP-driven Guest CLIs (`claude`, `codex`, `agy`, `opencode`, `dsh`), runs an ACP `session/prompt`
    ///   turn with real-time streaming updates (`ACPTurnEvent`) directly into the chat window!
    /// - For `.interactiveShell` (or tests without ACP), writes to Channel 0 PTY.
    public func sendUserPrompt(
        _ prompt: String,
        to sessionID: String,
        nativeConfigOverride: NativeAgentConfig? = nil
    ) async throws -> AgentSession {
        guard var session = sessions[sessionID] else {
            throw ControlPlaneError.sessionNotFound(sessionID)
        }

        if session.activeProvider == .nativeAPI {
            guard let cfg = nativeConfigOverride ?? nativeConfigs[sessionID] ?? defaultNativeConfig else {
                throw ControlPlaneError.nativeConfigMissing
            }
            let newMessages = try await nativeEngine.runTurn(
                session: session,
                userPrompt: prompt,
                config: cfg
            ) { [weak self] evt in
                await self?.emit(.nativeAgentEvent(sessionID: sessionID, event: evt))
            }
            session.messages.append(contentsOf: newMessages)
            session.lastActiveAt = Date()
            sessions[sessionID] = session
            emit(.sessionUpdated(session))

            if let notifications {
                await notifications.dispatch(RecallNotificationPayload(
                    kind: .taskCompleted,
                    title: "Task Completed",
                    body: "Session '\(session.title)' finished native agent turn.",
                    sessionID: sessionID
                ))
            }
            return session
        }

        // ACP-driven agent path: structured JSON-RPC over guest bridge, streamed straight into chat transcript.
        if session.activeProvider.usesACP, let acpManager {
            let hasClient = await acpManager.client(for: sessionID) != nil
            if session.runtimeState != .active || !hasClient {
                session = try await activateSession(sessionID)
            }
            session.messages.append(CanonicalMessage(
                role: .user,
                provider: session.activeProvider,
                modelID: session.activeModelID,
                content: prompt
            ))
            session.lastActiveAt = Date()
            sessions[sessionID] = session
            emit(.sessionUpdated(session))

            let effectivePrompt: String
            if let handoffPrefix = pendingHandoffBootstrap.removeValue(forKey: sessionID) {
                effectivePrompt = "\(handoffPrefix)\n\n---\nUser request:\n\(prompt)"
            } else {
                effectivePrompt = prompt
            }

            let turnResult = try await acpManager.sendPrompt(effectivePrompt, to: sessionID) { [weak self] evt in
                await self?.emit(.acpTurnEvent(sessionID: sessionID, event: evt))
            }

            guard var updated = sessions[sessionID] else {
                throw ControlPlaneError.sessionNotFound(sessionID)
            }
            for tool in turnResult.toolCalls {
                let summary = tool.detail.isEmpty ? tool.title : tool.detail
                updated.messages.append(CanonicalMessage(
                    role: .tool,
                    provider: updated.activeProvider,
                    modelID: updated.activeModelID,
                    content: summary,
                    toolName: tool.title,
                    toolCallID: tool.toolCallID
                ))
            }
            let replyText = turnResult.assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !replyText.isEmpty {
                updated.messages.append(CanonicalMessage(
                    role: .assistant,
                    provider: updated.activeProvider,
                    modelID: updated.activeModelID,
                    content: turnResult.assistantText
                ))
            } else if turnResult.stopReason == "cancelled" {
                updated.messages.append(CanonicalMessage(
                    role: .system,
                    provider: updated.activeProvider,
                    modelID: updated.activeModelID,
                    content: "已中断本次回答。"
                ))
            }
            updated.lastActiveAt = Date()
            sessions[sessionID] = updated
            emit(.sessionUpdated(updated))

            if let notifications {
                await notifications.dispatch(RecallNotificationPayload(
                    kind: .taskCompleted,
                    title: "Agent Replied",
                    body: "Session '\(updated.title)' finished turn.",
                    sessionID: sessionID
                ))
            }
            return updated
        }

        // PTY path (Debian Shell, or tests without ACP): record prompt & write to Channel 0.
        if session.runtimeState != .active {
            session = try await activateSession(sessionID)
        }
        session.messages.append(CanonicalMessage(
            role: .user,
            provider: session.activeProvider,
            modelID: session.activeModelID,
            content: prompt
        ))
        session.lastActiveAt = Date()
        sessions[sessionID] = session
        emit(.sessionUpdated(session))

        if let vbus = bus as? VirtioSerialBus, await vbus.activePTYSessionID != sessionID {
            let _: JSONValue? = try? await bus.call(method: ACPMethod.processSwitchPTY,
                                                    params: ProcessControlParams(sessionID: sessionID))
        }
        if let data = prompt.data(using: .utf8) {
            try await bus.writePTYInput(data)
            try? await Task.sleep(nanoseconds: 120_000_000)
            try await bus.writePTYInput(Data([0x0D]))
        }
        return session
    }

    /// Cancels an in-flight ACP turn via `session/cancel` (or sends Ctrl-C on PTY sessions).
    /// When `force` is true (e.g. second tap of Stop), forcefully kills the guest process tree so a stuck tool call stops immediately.
    public func cancelActiveTurn(sessionID: String, force: Bool = false) async {
        await approvals.cancelPendingApprovals(forSession: sessionID, reason: force ? "Force stopped by user" : "Interrupted by user")
        guard var session = sessions[sessionID] else { return }
        if session.activeProvider.usesACP, let acpManager {
            if force {
                await diagnostics?.note("acp-cp: force-killing session=\(sessionID)")
                await acpManager.stopSession(sessionID, forceKill: true)
                try? await scheduler.recycleSession(sessionID, forceKill: true)
                session.runtimeState = .idle
                session.guestPID = nil
                sessions[sessionID] = session
                emit(.sessionUpdated(session))
            } else {
                await acpManager.cancelTurn(sessionID: sessionID)
            }
        } else if session.activeProvider != .nativeAPI {
            if force {
                try? await scheduler.recycleSession(sessionID, forceKill: true)
                session.runtimeState = .exited
                session.guestPID = nil
                sessions[sessionID] = session
                emit(.sessionUpdated(session))
            } else {
                try? await bus.writePTYInput(Data([0x03]))
            }
        }
    }

    /// Returns live models advertised by the ACP agent for `sessionID`, if any.
    public func availableModels(for sessionID: String) async -> [ACPSelectChoice] {
        await acpManager?.availableModels(for: sessionID) ?? []
    }

    /// Returns live reasoning effort choices advertised by the ACP agent for `sessionID`, if any.
    public func availableEfforts(for sessionID: String) async -> [ACPSelectChoice] {
        await acpManager?.availableEfforts(for: sessionID) ?? []
    }

    /// Record assistant output or structured tool notes into canonical history (for handoff fidelity).
    public func appendCanonicalMessage(_ message: CanonicalMessage, to sessionID: String) {
        guard var session = sessions[sessionID] else { return }
        session.messages.append(message)
        session.lastActiveAt = Date()
        sessions[sessionID] = session
        emit(.sessionUpdated(session))
    }

    /// Fetch zero-copy structured diffs for `sessionID`'s Git worktree.
    public func diffForSession(_ sessionID: String) async throws -> [FileDiff] {
        guard let session = sessions[sessionID] else {
            throw ControlPlaneError.sessionNotFound(sessionID)
        }
        return try await worktrees.diffWorktree(atHostPath: session.worktreePath)
    }

    /// Change a session's model / reasoning effort. A running guest CLI is restarted so the new
    /// flags take effect (the CLI's in-memory conversation is lost; the worktree is untouched).
    public func updateModelSettings(_ sessionID: String, modelID: String?, reasoningEffort: String?) async throws -> AgentSession {
        guard var session = sessions[sessionID] else { throw ControlPlaneError.sessionNotFound(sessionID) }
        session.activeModelID = (modelID?.isEmpty ?? true) ? nil : modelID
        session.reasoningEffort = (reasoningEffort?.isEmpty ?? true) ? nil : reasoningEffort
        sessions[sessionID] = session
        emit(.sessionUpdated(session))

        let provider = session.activeProvider
        guard provider.requiresGuestHarnessProcess,
              let slot = await scheduler.slot(for: sessionID), slot.state == .active || slot.state == .frozen else {
            return session
        }

        // For ACP sessions, try live model/effort switch via `session/set_config_option` first (preserves conversation!).
        if provider.usesACP, let acpManager {
            if slot.state == .active,
               await acpManager.updateModelSettings(sessionID, modelID: session.activeModelID, reasoningEffort: session.reasoningEffort) {
                return session
            }
            await acpManager.stopSession(sessionID, forceKill: slot.state == .frozen)
            return try await activateSession(sessionID)
        }

        try? await scheduler.recycleSession(sessionID, forceKill: slot.state == .frozen)
        // Wait for PID 1 to reap the old process before spawning the replacement under the same id.
        var lastError: Error?
        for attempt in 0..<20 {
            try? await Task.sleep(nanoseconds: attempt == 0 ? 300_000_000 : 250_000_000)
            do { return try await activateSession(sessionID) }
            catch { lastError = error }
            if attempt == 8 { try? await scheduler.recycleSession(sessionID, forceKill: true) }
        }
        throw lastError ?? ControlPlaneError.sessionNotFound(sessionID)
    }

    /// Live-updates a session's t3code-style permission mode (`approvalRequired`, `autoAcceptEdits`, `auto`, `fullAccess`).
    /// Takes effect immediately on the next tool call / turn without restarting the CLI process.
    public func updateRuntimeMode(_ sessionID: String, mode: AgentRuntimeMode) async throws -> AgentSession {
        guard var session = sessions[sessionID] else { throw ControlPlaneError.sessionNotFound(sessionID) }
        session.runtimeMode = mode
        sessions[sessionID] = session
        await approvals.setRuntimeMode(mode, forSession: sessionID)
        if session.activeProvider.usesACP, let acpManager {
            await acpManager.applyRuntimeMode(mode, for: sessionID)
        }
        emit(.sessionUpdated(session))
        return session
    }

    /// Resize the PTY attached to `sessionID`.
    public func resizePTY(sessionID: String, rows: UInt16, cols: UInt16) async throws {
        let _: JSONValue = try await bus.call(
            method: ACPMethod.processResizePTY,
            params: ProcessResizeParams(sessionID: sessionID, rows: rows, cols: cols)
        )
    }

    /// Close a session, terminate its guest process if active, and optionally prune its Git worktree.
    public func closeSession(_ sessionID: String, removeWorktree: Bool = false) async throws {
        guard let session = sessions.removeValue(forKey: sessionID) else {
            throw ControlPlaneError.sessionNotFound(sessionID)
        }
        await approvals.clearSession(sessionID)
        if session.activeProvider.requiresGuestHarnessProcess || session.activeProvider == .interactiveShell {
            await diagnostics?.note("acp-cp: closing session=\(sessionID) provider=\(session.activeProvider.rawValue) (SIGKILL process tree)")
            await acpManager?.stopSession(sessionID, forceKill: true)
            try? await scheduler.recycleSession(sessionID, forceKill: true)
        }
        pendingHandoffBootstrap.removeValue(forKey: sessionID)
        if removeWorktree && session.worktreePath != session.repositoryPath {
            let wtName = URL(fileURLWithPath: session.worktreePath).lastPathComponent
            let desc = WorktreeDescriptor(
                taskID: sessionID,
                worktreeName: wtName,
                branchName: session.gitBranch,
                repositoryHostPath: session.repositoryPath,
                worktreeHostPath: session.worktreePath,
                worktreeGuestPath: session.guestWorktreePath
            )
            try? await worktrees.removeWorktree(desc)
        }
        if focusedSessionID == sessionID {
            focusedSessionID = allSessions().first?.id
        }
        emit(.sessionRemoved(sessionID: sessionID))
    }

    /// Handle Guest PID 1 `process.exited` notification.
    public func handleProcessExited(_ evt: ProcessExitedPayload) async {
        // A late exit of a replaced process (model change / restart) must not mark the new one exited.
        if let slot = await scheduler.slot(for: evt.sessionID), let pid = slot.pid, pid != evt.pid { return }
        await scheduler.markProcessExited(sessionID: evt.sessionID)
        guard var session = sessions[evt.sessionID] else { return }
        session.runtimeState = .exited
        session.guestPID = nil
        sessions[evt.sessionID] = session
        emit(.sessionUpdated(session))

        if let notifications {
            let ok = evt.exitCode == 0
            await notifications.dispatch(RecallNotificationPayload(
                kind: ok ? .taskCompleted : .taskFailed,
                title: ok ? "Agent Finished" : "Agent Exited (\(evt.exitCode))",
                body: "Session '\(session.title)' exited.",
                sessionID: evt.sessionID
            ))
        }
    }

    /// Handle ACP agent process exit reported by `ACPGuestBridge`.
    public func handleACPProcessExited(sessionID: String, exitCode: Int, reason: String) async {
        await scheduler.markProcessExited(sessionID: sessionID)
        guard var session = sessions[sessionID] else { return }
        session.runtimeState = .exited
        session.guestPID = nil
        sessions[sessionID] = session
        emit(.sessionUpdated(session))
        if !reason.isEmpty {
            await diagnostics?.note("cp: acp exited session=\(sessionID) code=\(exitCode) \(reason)")
        }
    }

    public func handleMemoryPressure(_ level: MemoryPressureLevel) async {
        await scheduler.handleMemoryPressure(level, focusedSessionID: focusedSessionID)
    }

    private func emit(_ event: ControlPlaneEvent) {
        switch event {
        case .sessionCreated, .sessionUpdated, .sessionRemoved, .providerHandedOff:
            persistSessions()
        case .harnessEvicted, .nativeAgentEvent, .acpTurnEvent:
            break
        }
        for cont in eventContinuations.values {
            cont.yield(event)
        }
    }

    private func persistSessions() {
        guard let sessionStore else { return }
        let archive = PersistedSessionArchive(
            focusedSessionID: focusedSessionID,
            sessions: allSessions()
        )
        sessionStore.save(archive)
    }

    private static func buildResumeContext(for session: AgentSession) -> String {
        let relevant = session.messages.filter { $0.role == .user || $0.role == .assistant }.suffix(12)
        guard !relevant.isEmpty else { return "" }
        var lines: [String] = [
            "[MobileCode Session Resumed After App Restart]",
            "Title: \(session.title)",
            "Branch: \(session.gitBranch)",
            "Workspace: \(session.guestWorktreePath)",
            "Recent conversation history (for continuity):"
        ]
        var totalChars = 0
        for msg in relevant {
            let roleLabel = msg.role == .user ? "User" : "Assistant"
            let raw = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            let snippet = raw.count > 800 ? String(raw.prefix(800)) + "…" : raw
            let entry = "- \(roleLabel): \(snippet)"
            if totalChars + entry.count > 6000 { break }
            lines.append(entry)
            totalChars += entry.count
        }
        return lines.joined(separator: "\n")
    }

    private func removeSubscriber(id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }
}
