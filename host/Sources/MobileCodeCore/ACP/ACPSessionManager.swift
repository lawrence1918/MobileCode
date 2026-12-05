import Foundation

/// Factory that creates an `ACPTransport` for a given launch configuration (production uses `ACPGuestBridge`;
/// unit tests inject an in-memory mock ACP transport).
public protocol ACPTransportFactory: Sendable {
    func openTransport(for config: ACPLaunchConfig) async throws -> (transport: ACPTransport, bridgeToken: String?)
    func signalSession(_ sessionID: String, signal: String) async throws
}

public struct GuestBridgeACPTransportFactory: ACPTransportFactory {
    public let bridge: ACPGuestBridge

    public init(bridge: ACPGuestBridge) {
        self.bridge = bridge
    }

    public func openTransport(for config: ACPLaunchConfig) async throws -> (transport: ACPTransport, bridgeToken: String?) {
        let transport = try await bridge.openTransport()
        let token = await bridge.token()
        return (transport, token)
    }

    public func signalSession(_ sessionID: String, signal: String) async throws {
        try await bridge.signalSession(sessionID, signal: signal)
    }
}

/// Manages active ACP agent sessions across all ACP-capable providers (`antigravity`, `claudeCode`,
/// `codex`, `openCode`, `deepSeekHarness`), routing permissions through `ApprovalGateway` and
/// exposing live model/config discovery and turn streaming to `AgentControlPlane`.
public actor ACPSessionManager {
    private let transportFactory: ACPTransportFactory
    private let approvals: ApprovalGateway
    private var diagnostics: DiagnosticLog?
    private var onAuthURL: (@Sendable (URL) async -> Void)?
    private var onSessionExited: (@Sendable (String, Int, String) async -> Void)?

    private var clients: [String: ACPSessionClient] = [:]

    public init(
        transportFactory: ACPTransportFactory,
        approvals: ApprovalGateway,
        diagnostics: DiagnosticLog? = nil
    ) {
        self.transportFactory = transportFactory
        self.approvals = approvals
        self.diagnostics = diagnostics
    }

    public func setDiagnostics(_ log: DiagnosticLog?) {
        self.diagnostics = log
    }

    public func setCallbacks(
        onAuthURL: (@Sendable (URL) async -> Void)? = nil,
        onSessionExited: (@Sendable (String, Int, String) async -> Void)? = nil
    ) {
        self.onAuthURL = onAuthURL
        self.onSessionExited = onSessionExited
    }

    public func client(for sessionID: String) -> ACPSessionClient? {
        clients[sessionID]
    }

    /// Launches and initializes an ACP session for `session`, returning `(pid, setupInfo)`.
    public func startSession(
        _ session: AgentSession,
        launchArgs: [String] = [],
        env: [String: String] = [:]
    ) async throws -> (pid: Int?, setup: ACPSessionSetupInfo) {
        if let existing = clients[session.id], await !(existing.isClosed), let setup = await existing.setupInfo {
            return (await existing.guestPID, setup)
        }
        await stopSession(session.id)

        let spec = Self.makeLaunchConfig(for: session, extraArgs: launchArgs, env: env)
        await diagnostics?.note("acp-mgr: starting \(session.activeProvider.rawValue) session=\(session.id) mode=\(spec.mode) cmd=\(spec.command) args=\(spec.args.joined(separator: " ")) cwd=\(spec.cwd)")

        let (transport, bridgeToken) = try await transportFactory.openTransport(for: spec)
        let wiredConfig = ACPLaunchConfig(
            sessionID: spec.sessionID,
            provider: spec.provider,
            mode: spec.mode,
            command: spec.command,
            args: spec.args,
            cwd: spec.cwd,
            env: spec.env,
            initialModelID: spec.initialModelID,
            initialReasoningEffort: spec.initialReasoningEffort,
            authenticateEagerly: spec.authenticateEagerly,
            authMethodID: spec.authMethodID,
            bridgeToken: bridgeToken
        )

        let gateway = self.approvals
        let sessionID = session.id
        let cwd = session.guestWorktreePath
        let diag = self.diagnostics
        let authCB = self.onAuthURL
        let exitCB = self.onSessionExited

        let client = ACPSessionClient(
            transport: transport,
            config: wiredConfig,
            permissionHandler: { req in
                await Self.evaluatePermission(req, sessionID: sessionID, cwd: cwd, gateway: gateway)
            },
            diagnosticHandler: { msg in
                await diag?.note(msg)
            },
            authURLHandler: { url in
                await authCB?(url)
            },
            exitHandler: { code, reason in
                await exitCB?(sessionID, code, reason)
            }
        )

        do {
            let setup = try await client.start()
            clients[session.id] = client
            let effectiveMode = await approvals.effectiveRuntimeMode(forSession: session.id)
            _ = await client.applyRuntimeMode(effectiveMode)
            return (await client.guestPID, setup)
        } catch {
            await client.close()
            await diagnostics?.note("acp-mgr: start failed session=\(session.id): \(error.localizedDescription)")
            throw error
        }
    }

    public func sendPrompt(
        _ prompt: String,
        to sessionID: String,
        onEvent: (@Sendable (ACPTurnEvent) async -> Void)? = nil
    ) async throws -> ACPPromptTurnResult {
        guard let client = clients[sessionID], await !(client.isClosed) else {
            throw ACPClientError.sessionNotStarted
        }
        return try await client.sendPrompt(prompt, onEvent: onEvent)
    }

    public func cancelTurn(sessionID: String) async {
        await clients[sessionID]?.cancelTurn()
    }

    public func freezeSession(_ sessionID: String) async throws {
        try await transportFactory.signalSession(sessionID, signal: "SIGSTOP")
    }

    public func resumeSession(_ sessionID: String) async throws {
        try await transportFactory.signalSession(sessionID, signal: "SIGCONT")
    }

    public func stopSession(_ sessionID: String, forceKill: Bool = false) async {
        let client = clients.removeValue(forKey: sessionID)
        // Always explicitly signal the guest bridge process tree (do not rely solely on Slirp TCP FIN).
        let sig = forceKill ? "SIGKILL" : "SIGTERM"
        try? await transportFactory.signalSession(sessionID, signal: sig)
        if let client {
            await client.close()
        }
    }

    public func updateModelSettings(_ sessionID: String, modelID: String?, reasoningEffort: String?) async -> Bool {
        guard let client = clients[sessionID], await !(client.isClosed) else { return false }
        var applied = false
        if let m = modelID, !m.isEmpty {
            if (try? await client.setModel(m)) == true { applied = true }
        }
        if let e = reasoningEffort, !e.isEmpty {
            if (try? await client.setReasoningEffort(e)) == true { applied = true }
        }
        return applied
    }

    public func availableModels(for sessionID: String) async -> [ACPSelectChoice] {
        await clients[sessionID]?.availableModels ?? []
    }

    public func availableEfforts(for sessionID: String) async -> [ACPSelectChoice] {
        await clients[sessionID]?.availableEfforts ?? []
    }

    /// Live-applies a new runtime permission mode to an active ACP session (zero restart).
    public func applyRuntimeMode(_ mode: AgentRuntimeMode, for sessionID: String) async {
        guard let client = clients[sessionID], await !(client.isClosed) else { return }
        _ = await client.applyRuntimeMode(mode)
    }

    // MARK: - Provider Launch Specs (referencing t3code)

    /// Internal launch-environment marker set by `HarnessManager` when Relay/Gateway mode is active
    /// for a harness (stripped before spawning the child process so CLI env stays clean).
    public static let relayActiveEnvKey = "MC_INTERNAL_RELAY_ACTIVE"

    public static func makeLaunchConfig(
        for session: AgentSession,
        extraArgs: [String] = [],
        env: [String: String] = [:]
    ) -> ACPLaunchConfig {
        var fullEnv = env
        let isRelayActive = fullEnv.removeValue(forKey: Self.relayActiveEnvKey) == "1"
        fullEnv["HOME"] = fullEnv["HOME"] ?? "/root"
        fullEnv["PATH"] = fullEnv["PATH"] ?? "/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        fullEnv["MOBILECODE_SESSION_ID"] = session.id

        switch session.activeProvider {
        case .antigravity:
            // Mirrors t3code/apps/server/src/provider/antigravityAuthSupport.ts & AntigravityAcpSupport.ts.
            // When Enterprise Gateway relay is configured in ~/.gemini/config/config.json, do NOT force
            // eager `oauth-personal` Google login.
            fullEnv["AGY_ACP_FORCE_FILE_STORAGE"] = "1"
            fullEnv["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
            fullEnv["SSH_CONNECTION"] = fullEnv["SSH_CONNECTION"] ?? "127.0.0.1 0 127.0.0.1 0"
            fullEnv["PYTHONUNBUFFERED"] = "1"
            return ACPLaunchConfig(
                sessionID: session.id,
                provider: .antigravity,
                mode: "native-acp",
                command: "agy",
                args: ["acp"],
                cwd: session.guestWorktreePath,
                env: fullEnv,
                initialModelID: session.activeModelID,
                initialReasoningEffort: session.reasoningEffort,
                authenticateEagerly: !isRelayActive,
                authMethodID: isRelayActive ? nil : "oauth-personal"
            )

        case .openCode:
            return ACPLaunchConfig(
                sessionID: session.id,
                provider: .openCode,
                mode: "native-acp",
                command: "opencode",
                args: ["acp"],
                cwd: session.guestWorktreePath,
                env: fullEnv,
                initialModelID: session.activeModelID,
                initialReasoningEffort: session.reasoningEffort
            )

        case .deepSeekHarness:
            // Mirrors t3code/docs/user/providers-acp.md (`dsh --profile acp`).
            return ACPLaunchConfig(
                sessionID: session.id,
                provider: .deepSeekHarness,
                mode: "native-acp",
                command: "dsh",
                args: ["--profile", "acp"],
                cwd: session.guestWorktreePath,
                env: fullEnv,
                initialModelID: session.activeModelID,
                initialReasoningEffort: session.reasoningEffort
            )

        case .claudeCode:
            // Bridge automatically prefers `claude-agent-acp` when installed, else wraps `claude -p stream-json`.
            let args = session.activeProvider.modelArgs(model: session.activeModelID, effort: session.reasoningEffort) + extraArgs
            return ACPLaunchConfig(
                sessionID: session.id,
                provider: .claudeCode,
                mode: "claude-auto",
                command: "claude",
                args: args,
                cwd: session.guestWorktreePath,
                env: fullEnv,
                initialModelID: session.activeModelID,
                initialReasoningEffort: session.reasoningEffort
            )

        case .codex:
            // Bridge automatically prefers `codex-acp` when installed, else wraps `codex app-server`.
            let args = session.activeProvider.modelArgs(model: session.activeModelID, effort: session.reasoningEffort) + extraArgs
            return ACPLaunchConfig(
                sessionID: session.id,
                provider: .codex,
                mode: "codex-auto",
                command: "codex",
                args: args,
                cwd: session.guestWorktreePath,
                env: fullEnv,
                initialModelID: session.activeModelID,
                initialReasoningEffort: session.reasoningEffort
            )

        case .nativeAPI, .interactiveShell:
            return ACPLaunchConfig(
                sessionID: session.id,
                provider: session.activeProvider,
                mode: "native-acp",
                command: session.activeProvider.guestCommand,
                args: extraArgs,
                cwd: session.guestWorktreePath,
                env: fullEnv
            )
        }
    }

    // MARK: - ACP Permission -> ApprovalGateway bridge (mirroring t3code clientPolicy.ts)

    static func evaluatePermission(
        _ req: ACPPermissionRequest,
        sessionID: String,
        cwd: String,
        gateway: ApprovalGateway
    ) async -> String? {
        let allowOnceOption = req.options.first(where: { $0.kind == "allow_once" })?.optionID
            ?? req.options.first(where: { $0.kind == "allow_always" })?.optionID
            ?? req.options.first?.optionID
        let allowAlwaysOption = req.options.first(where: { $0.kind == "allow_always" })?.optionID
            ?? allowOnceOption
        let denyOption = req.options.first(where: { $0.kind == "reject_once" })?.optionID
            ?? req.options.first(where: { $0.kind == "reject_always" })?.optionID

        // 1. File reads, searches, and thinking never wait for approval (t3code clientPolicy.ts).
        let loweredKind = req.kind.lowercased()
        if loweredKind == "read" || loweredKind == "search" || loweredKind == "think" {
            return allowOnceOption
        }

        let actionType: String
        switch loweredKind {
        case "execute": actionType = "shell_exec"
        case "edit": actionType = "file_write"
        case "delete": actionType = "file_delete"
        case "move": actionType = "file_write"
        case "fetch": actionType = "network"
        default: actionType = req.command != nil ? "shell_exec" : (req.filePath != nil ? "file_write" : "tool_use")
        }

        let approvalReq = ApprovalRequestPayload(
            requestID: "acp-\(req.toolCallID)-\(UUID().uuidString.prefix(6))",
            sessionID: sessionID,
            actionType: actionType,
            command: req.command ?? (actionType == "shell_exec" ? req.title : nil),
            filePath: req.filePath,
            cwd: cwd
        )

        let mode = await gateway.effectiveRuntimeMode(forSession: sessionID)
        let (risk, _) = CommandRiskAnalyzer.evaluate(approvalReq)
        let isMutation = loweredKind == "edit" || loweredKind == "delete" || loweredKind == "move"
        let staysInWorkspace = ApprovalGateway.isPathWithinWorkspace(req.filePath, cwd: cwd)

        // 2. Evaluate live t3code-style runtimeMode disposition before prompting user.
        switch mode {
        case .fullAccess:
            if risk < .critical {
                return allowOnceOption
            }
        case .autoAcceptEdits:
            if isMutation && staysInWorkspace {
                return allowOnceOption
            }
        case .auto:
            if (isMutation && staysInWorkspace) || risk == .low {
                return allowOnceOption
            }
        case .approvalRequired:
            break
        }

        // 3. Defer to ApprovalGateway (checks per-session grants, else suspends for user card / notification).
        let decision = await gateway.evaluate(approvalReq, forcePrompt: true)
        if !decision.approved { return denyOption }
        if await gateway.hasSessionGrant(sessionID: sessionID, actionType: actionType) {
            return allowAlwaysOption
        }
        return allowOnceOption
    }
}
