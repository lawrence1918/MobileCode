import Foundation

/// Launch specification for opening a single ACP agent session over `ACPGuestBridge` (or a direct `ACPTransport` in tests).
public struct ACPLaunchConfig: Equatable, Sendable {
    public let sessionID: String
    public let provider: AgentProviderKind
    public let mode: String // "native-acp" | "claude-auto" | "codex-auto"
    public let command: String
    public let args: [String]
    public let cwd: String
    public let env: [String: String]
    public let initialModelID: String?
    public let initialReasoningEffort: String?
    public let authenticateEagerly: Bool
    public let authMethodID: String?
    public let bridgeToken: String?

    public init(
        sessionID: String,
        provider: AgentProviderKind,
        mode: String = "native-acp",
        command: String,
        args: [String] = [],
        cwd: String,
        env: [String: String] = [:],
        initialModelID: String? = nil,
        initialReasoningEffort: String? = nil,
        authenticateEagerly: Bool = false,
        authMethodID: String? = nil,
        bridgeToken: String? = nil
    ) {
        self.sessionID = sessionID
        self.provider = provider
        self.mode = mode
        self.command = command
        self.args = args
        self.cwd = cwd
        self.env = env
        self.initialModelID = initialModelID
        self.initialReasoningEffort = initialReasoningEffort
        self.authenticateEagerly = authenticateEagerly
        self.authMethodID = authMethodID
        self.bridgeToken = bridgeToken
    }
}

/// Output of a completed ACP `session/prompt` turn.
public struct ACPPromptTurnResult: Equatable, Sendable {
    public let stopReason: String
    public let assistantText: String
    public let thoughtText: String
    public let toolCalls: [ACPToolCallState]

    public init(
        stopReason: String,
        assistantText: String,
        thoughtText: String = "",
        toolCalls: [ACPToolCallState] = []
    ) {
        self.stopReason = stopReason
        self.assistantText = assistantText
        self.thoughtText = thoughtText
        self.toolCalls = toolCalls
    }
}

/// Actor driving a single ACP (Agent Client Protocol) JSON-RPC 2.0 session over NDJSON stdio/TCP.
/// Modeled directly after `t3code`'s `AcpSessionRuntime.ts` and `AntigravityAcpSupport.ts`.
public actor ACPSessionClient {
    public typealias PermissionHandler = @Sendable (ACPPermissionRequest) async -> String?
    public typealias DiagnosticHandler = @Sendable (String) async -> Void
    public typealias AuthURLHandler = @Sendable (URL) async -> Void
    public typealias ExitHandler = @Sendable (Int, String) async -> Void

    private let transport: ACPTransport
    private let config: ACPLaunchConfig
    private let permissionHandler: PermissionHandler?
    private let diagnosticHandler: DiagnosticHandler?
    private let authURLHandler: AuthURLHandler?
    private let exitHandler: ExitHandler?

    private var nextReqID: Int64 = 0
    private var pendingRequests: [ACPJSONRPCID: CheckedContinuation<ACPWireMessage, Error>] = [:]
    private var pendingTimeouts: [ACPJSONRPCID: Task<Void, Never>] = [:]
    private var readTask: Task<Void, Never>?
    private var openedContinuation: CheckedContinuation<Int?, Error>?
    private var openTimeoutTask: Task<Void, Never>?

    public private(set) var guestPID: Int?
    public private(set) var setupInfo: ACPSessionSetupInfo?
    public private(set) var configOptions: [ACPConfigOption] = []
    public private(set) var availableModels: [ACPSelectChoice] = []
    public private(set) var availableEfforts: [ACPSelectChoice] = []
    public private(set) var currentModelID: String?
    public private(set) var currentModeID: String?
    public private(set) var isClosed = false

    private var stderrLines: [String] = []

    // Active turn accumulation state
    private var activeTurnEventHandler: (@Sendable (ACPTurnEvent) async -> Void)?
    private var activeAssistantText = ""
    private var activeThoughtText = ""
    private var activeToolCalls: [String: ACPToolCallState] = [:]
    private var activeToolCallOrder: [String] = []

    public init(
        transport: ACPTransport,
        config: ACPLaunchConfig,
        permissionHandler: PermissionHandler? = nil,
        diagnosticHandler: DiagnosticHandler? = nil,
        authURLHandler: AuthURLHandler? = nil,
        exitHandler: ExitHandler? = nil
    ) {
        self.transport = transport
        self.config = config
        self.permissionHandler = permissionHandler
        self.diagnosticHandler = diagnosticHandler
        self.authURLHandler = authURLHandler
        self.exitHandler = exitHandler
    }

    /// Connects (performing bridge handshake when `config.bridgeToken != nil`), negotiates ACP
    /// `initialize` (v2 with automatic v1 fallback), authenticates when needed, and opens `session/new`.
    public func start() async throws -> ACPSessionSetupInfo {
        startReadLoop()

        if let token = config.bridgeToken {
            let pid = try await performBridgeOpen(token: token)
            self.guestPID = pid
        }

        // 1. ACP initialize (v2 preview with automatic v1 fallback, matching t3code).
        let initInfo = try await negotiateInitialize()
        await diagnosticHandler?("acp[\(config.sessionID)]: initialized protocol=\(initInfo.protocolVersion) agent=\(initInfo.agentInfo?.name ?? "?") \(initInfo.agentInfo?.version ?? "")")

        // 2. Eager authentication (Antigravity selects credential source from methodId).
        var authenticated = false
        if config.authenticateEagerly {
            let methodID = config.authMethodID ?? initInfo.authMethods.first?.id ?? "oauth-personal"
            do {
                _ = try await callRPC(
                    method: "authenticate",
                    params: .object(["methodId": .string(methodID)]),
                    timeoutSeconds: 90
                )
                authenticated = true
            } catch let err as ACPClientError {
                if Self.isAuthRequiredError(err) {
                    throw ACPClientError.authRequired("\(config.provider.displayName) 未登录或认证已失效，请在 设置 → Agent Harness 中重新登录。（\(err.localizedDescription)）")
                }
                if case .rpcError(let code, _) = err, code == -32601 {
                    // Agent does not implement authenticate; continue to session/new.
                } else {
                    await diagnosticHandler?("acp[\(config.sessionID)]: eager authenticate note: \(err.localizedDescription)")
                }
            }
        }

        // 3. ACP session/new (with automatic authenticate-on-auth-required retry, matching t3code).
        let setupRaw: JSONValue
        do {
            setupRaw = try await createSessionRPC()
        } catch let err as ACPClientError where !authenticated && Self.isAuthRequiredError(err) {
            if let methodID = config.authMethodID ?? initInfo.authMethods.first(where: { $0.type == nil || $0.type == "agent" })?.id {
                _ = try await callRPC(
                    method: "authenticate",
                    params: .object(["methodId": .string(methodID)]),
                    timeoutSeconds: 90
                )
                setupRaw = try await createSessionRPC()
            } else {
                throw ACPClientError.authRequired("\(config.provider.displayName) 需要登录，请在 设置 → Agent Harness 中完成登录。")
            }
        }

        let setup = try ACPWireParser.parseSessionSetup(setupRaw, initialize: initInfo)
        self.setupInfo = setup
        self.availableModels = setup.availableModels
        self.currentModelID = setup.currentModelID
        self.currentModeID = setup.modes?.currentModeID
        applyConfigOptions(setup.configOptions)

        await diagnosticHandler?("acp[\(config.sessionID)]: session/new ok id=\(setup.sessionID) models=\(setup.availableModels.count) configOptions=\(setup.configOptions.count)")

        // 4. Apply initial model / reasoning effort if requested (best-effort so unsupported models never break startup).
        if let m = config.initialModelID, !m.isEmpty {
            _ = try? await setModel(m)
        }
        if let e = config.initialReasoningEffort, !e.isEmpty {
            _ = try? await setReasoningEffort(e)
        }

        return setup
    }

    /// Sends a user prompt over ACP `session/prompt`, streaming live updates via `onEvent` until turn completion.
    public func sendPrompt(
        _ text: String,
        onEvent: (@Sendable (ACPTurnEvent) async -> Void)? = nil
    ) async throws -> ACPPromptTurnResult {
        guard let sessionID = setupInfo?.sessionID else {
            throw ACPClientError.sessionNotStarted
        }

        activeTurnEventHandler = onEvent
        activeAssistantText = ""
        activeThoughtText = ""
        activeToolCalls.removeAll()
        activeToolCallOrder.removeAll()

        defer {
            activeTurnEventHandler = nil
        }

        let params: JSONValue = .object([
            "sessionId": .string(sessionID),
            "prompt": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text),
                ])
            ]),
        ])

        do {
            // No fixed wall-clock cutoff: autonomous coding turns can legitimately run for hours
            // (builds, simulations, multi-step research, or waiting on user approval).
            // Process crashes/disconnects still fail immediately via `handleTransportClosed`,
            // and the user can interrupt or force-kill at any time.
            let result = try await callRPC(method: "session/prompt", params: params, timeoutSeconds: 0)
            let stopReason = result["stopReason"]?.stringValue ?? "end_turn"
            let finalText = activeAssistantText
            let finalThought = activeThoughtText
            let orderedTools = activeToolCallOrder.compactMap { activeToolCalls[$0] }
            await diagnosticHandler?("acp[\(config.sessionID)]: prompt finished stopReason=\(stopReason) tools=\(orderedTools.count) chars=\(finalText.count)")
            await onEvent?(.turnCompleted(stopReason: stopReason, finalText: finalText))
            return ACPPromptTurnResult(
                stopReason: stopReason,
                assistantText: finalText,
                thoughtText: finalThought,
                toolCalls: orderedTools
            )
        } catch {
            let msg = error.localizedDescription
            await diagnosticHandler?("acp[\(config.sessionID)]: prompt failed: \(msg)")
            await onEvent?(.turnFailed(msg))
            throw error
        }
    }

    /// Sends ACP `session/cancel` notification to interrupt an in-flight turn.
    public func cancelTurn() async {
        guard let sessionID = setupInfo?.sessionID else { return }
        let notif = ACPWireMessage(
            id: nil,
            method: "session/cancel",
            params: .object(["sessionId": .string(sessionID)])
        )
        try? await sendWireMessage(notif)
    }

    /// Live-switches the model using ACP `session/set_config_option` (or v1 `session/set_model`).
    /// Returns true if the agent accepted the live update (no process restart needed).
    @discardableResult
    public func setModel(_ requestedModel: String) async throws -> Bool {
        guard let sessionID = setupInfo?.sessionID else { return false }
        let trimmed = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if let opt = configOptions.first(where: { $0.category == "model" || $0.id == "model" }) {
            let resolved = resolveChoiceValue(trimmed, in: opt.options) ?? trimmed
            if resolved == opt.currentValue { return true }
            let res = try await callRPC(
                method: "session/set_config_option",
                params: .object([
                    "sessionId": .string(sessionID),
                    "configId": .string(opt.id),
                    "value": .string(resolved),
                ]),
                timeoutSeconds: 30
            )
            let updated = ACPWireParser.parseConfigOptions(res["configOptions"])
            if !updated.isEmpty { applyConfigOptions(updated) }
            currentModelID = resolved
            return true
        }

        if !availableModels.isEmpty {
            let resolved = resolveChoiceValue(trimmed, in: availableModels) ?? trimmed
            _ = try await callRPC(
                method: "session/set_model",
                params: .object([
                    "sessionId": .string(sessionID),
                    "modelId": .string(resolved),
                ]),
                timeoutSeconds: 30
            )
            currentModelID = resolved
            return true
        }
        return false
    }

    /// Live-switches reasoning effort using ACP `session/set_config_option` when advertised by the agent.
    @discardableResult
    public func setReasoningEffort(_ effort: String) async throws -> Bool {
        guard let sessionID = setupInfo?.sessionID else { return false }
        let trimmed = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        guard let opt = configOptions.first(where: {
            let cat = ($0.category ?? "").lowercased()
            let id = $0.id.lowercased()
            return cat == "thought_level" || cat == "reasoning_effort" || cat == "thinking" ||
                   id.contains("effort") || id.contains("thought") || id.contains("thinking")
        }) else {
            return false
        }
        let resolved = resolveChoiceValue(trimmed, in: opt.options) ?? trimmed
        let res = try await callRPC(
            method: "session/set_config_option",
            params: .object([
                "sessionId": .string(sessionID),
                "configId": .string(opt.id),
                "value": .string(resolved),
            ]),
            timeoutSeconds: 30
        )
        let updated = ACPWireParser.parseConfigOptions(res["configOptions"])
        if !updated.isEmpty { applyConfigOptions(updated) }
        return true
    }

    /// Mirrors `t3code/apps/server/src/provider/acp/AntigravityAcpSupport.ts`:
    /// pushes native ACP `session/set_mode` when the provider supports it (e.g. Antigravity's native `auto` vs `default`),
    /// leaving live `session/request_permission` decisions to `ApprovalGateway` without restarting the CLI.
    @discardableResult
    public func applyRuntimeMode(_ mode: AgentRuntimeMode) async -> Bool {
        guard let sessionID = setupInfo?.sessionID,
              let available = setupInfo?.modes?.availableModes,
              !available.isEmpty else {
            return false
        }
        let targetModeID: String
        switch config.provider {
        case .antigravity:
            if mode == .auto, available.contains(where: { $0.id == "auto" }) {
                targetModeID = "auto"
            } else if available.contains(where: { $0.id == "default" }) {
                targetModeID = "default"
            } else {
                return false
            }
        default:
            return false
        }
        if currentModeID == targetModeID { return true }
        do {
            _ = try await callRPC(
                method: "session/set_mode",
                params: .object([
                    "sessionId": .string(sessionID),
                    "modeId": .string(targetModeID),
                ]),
                timeoutSeconds: 15
            )
            currentModeID = targetModeID
            return true
        } catch {
            return false
        }
    }

    /// Closes the underlying transport and fails any pending continuations cleanly.
    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        readTask?.cancel()
        readTask = nil
        await transport.close()
        failAllPending(ACPClientError.disconnected("session closed"))
    }

    // MARK: - Handshake helpers

    private func performBridgeOpen(token: String) async throws -> Int? {
        var openObj: [String: JSONValue] = [
            "type": .string("open"),
            "token": .string(token),
            "session_id": .string(config.sessionID),
            "provider": .string(config.provider.rawValue),
            "mode": .string(config.mode),
            "command": .string(config.command),
            "args": .array(config.args.map(JSONValue.string)),
            "cwd": .string(config.cwd),
            "env": .object(config.env.mapValues(JSONValue.string)),
        ]
        if let m = config.initialModelID { openObj["model"] = .string(m) }
        if let e = config.initialReasoningEffort { openObj["effort"] = .string(e) }

        let line = try JSONEncoder().encode(JSONValue.object(openObj))

        return try await withCheckedThrowingContinuation { cont in
            self.openedContinuation = cont
            Task { [weak self] in
                do {
                    try await self?.transport.sendLine(line)
                } catch {
                    await self?.finishBridgeOpen(.failure(error))
                }
            }
            openTimeoutTask?.cancel()
            openTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 35_000_000_000)
                guard !Task.isCancelled else { return }
                await self?.finishBridgeOpen(.failure(ACPClientError.timeout("bridge open")))
            }
        }
    }

    private func finishBridgeOpen(_ result: Result<Int?, Error>) {
        openTimeoutTask?.cancel()
        openTimeoutTask = nil
        guard let cont = openedContinuation else { return }
        openedContinuation = nil
        switch result {
        case .success(let pid): cont.resume(returning: pid)
        case .failure(let err): cont.resume(throwing: err)
        }
    }

    private func negotiateInitialize() async throws -> ACPInitializeInfo {
        func sendInit(version: Int) async throws -> JSONValue {
            try await callRPC(
                method: "initialize",
                params: .object([
                    "protocolVersion": .int(Int64(version)),
                    "clientCapabilities": .object([
                        "fs": .object([
                            "readTextFile": .bool(false),
                            "writeTextFile": .bool(false),
                        ]),
                        "terminal": .bool(false),
                    ]),
                    "clientInfo": .object([
                        "name": .string("mobilecode"),
                        "title": .string("MobileCode"),
                        "version": .string("1.0.0"),
                    ]),
                ]),
                timeoutSeconds: 120
            )
        }

        do {
            let res = try await sendInit(version: 2)
            return ACPWireParser.parseInitializeResult(res)
        } catch let err as ACPClientError {
            // Strict ACP v1 agents may reject protocolVersion 2; fall back cleanly to v1.
            if case .rpcError = err {
                await diagnosticHandler?("acp[\(config.sessionID)]: initialize v2 rejected (\(err.localizedDescription)), retrying v1")
                let res = try await sendInit(version: 1)
                return ACPWireParser.parseInitializeResult(res)
            }
            throw err
        }
    }

    private func createSessionRPC() async throws -> JSONValue {
        try await callRPC(
            method: "session/new",
            params: .object([
                "cwd": .string(config.cwd),
                "mcpServers": .array([]),
            ]),
            timeoutSeconds: 120
        )
    }

    // MARK: - JSON-RPC plumbing

    private func callRPC(method: String, params: JSONValue, timeoutSeconds: TimeInterval) async throws -> JSONValue {
        guard !isClosed else { throw ACPClientError.disconnected("already closed") }
        nextReqID += 1
        let id = ACPJSONRPCID.int(nextReqID)
        let msg = ACPWireMessage(id: id, method: method, params: params)

        let response: ACPWireMessage = try await withCheckedThrowingContinuation { cont in
            pendingRequests[id] = cont
            Task { [weak self] in
                do {
                    try await self?.sendWireMessage(msg)
                } catch {
                    await self?.failPending(id: id, error: error)
                }
            }
            if timeoutSeconds > 0 {
                pendingTimeouts[id] = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await self?.failPending(id: id, error: ACPClientError.timeout(method))
                }
            }
        }

        if let rpcErr = response.error {
            throw ACPClientError.rpcError(code: rpcErr.code, message: rpcErr.message)
        }
        return response.result ?? .object([:])
    }

    private func sendWireMessage(_ message: ACPWireMessage) async throws {
        let data = try JSONEncoder().encode(message)
        try await transport.sendLine(data)
    }

    private func startReadLoop() {
        let stream = transport.incomingLines()
        readTask = Task { [weak self] in
            do {
                for try await line in stream {
                    await self?.handleIncomingLine(line)
                }
                await self?.handleTransportClosed(error: nil)
            } catch {
                await self?.handleTransportClosed(error: error)
            }
        }
    }

    private func handleIncomingLine(_ line: Data) async {
        // Handle bridge open ack before JSON-RPC traffic begins.
        if openedContinuation != nil,
           let val = try? JSONDecoder().decode(JSONValue.self, from: line),
           let type = val["type"]?.stringValue {
            if type == "opened" {
                finishBridgeOpen(.success(val["pid"]?.intValue))
                return
            } else if type == "error" {
                let msg = val["message"]?.stringValue ?? "spawn failed"
                finishBridgeOpen(.failure(ACPClientError.spawnFailed(msg)))
                return
            }
        }

        guard let msg = try? JSONDecoder().decode(ACPWireMessage.self, from: line) else {
            if let text = String(data: line, encoding: .utf8) {
                await diagnosticHandler?("acp[\(config.sessionID)] non-json: \(String(text.prefix(200)))")
            }
            return
        }

        if msg.isResponse, let id = msg.id {
            pendingTimeouts.removeValue(forKey: id)?.cancel()
            if let cont = pendingRequests.removeValue(forKey: id) {
                cont.resume(returning: msg)
            }
            return
        }

        if msg.isNotification, let method = msg.method {
            await handleNotification(method: method, params: msg.params)
            return
        }

        if msg.isRequest, let id = msg.id, let method = msg.method {
            // Handle inbound requests asynchronously so reading never deadlocks while waiting for user approval.
            let params = msg.params
            Task { [weak self] in
                await self?.handleInboundRequest(id: id, method: method, params: params)
            }
        }
    }

    private func handleNotification(method: String, params: JSONValue?) async {
        switch method {
        case "session/update":
            guard let params, let update = ACPWireParser.parseSessionUpdate(params) else { return }
            await processSessionUpdate(update)

        case "_mobilecode/stderr":
            if let text = params?["text"]?.stringValue, !text.isEmpty {
                stderrLines.append(text)
                if stderrLines.count > 40 { stderrLines.removeFirst(stderrLines.count - 40) }
                await diagnosticHandler?("acp[\(config.sessionID)] stderr: \(text)")
            }

        case "_mobilecode/auth_url":
            if let raw = params?["url"]?.stringValue, let url = URL(string: raw) {
                await diagnosticHandler?("acp[\(config.sessionID)] auth_url: \(url.host ?? raw)")
                await authURLHandler?(url)
            }

        case "_mobilecode/process_exited":
            let code = params?["exit_code"]?.intValue ?? -1
            let tail = params?["stderr_tail"]?.stringValue ?? stderrSummary()
            await diagnosticHandler?("acp[\(config.sessionID)] exited code=\(code) \(tail)")
            failAllPending(ACPClientError.disconnected(tail.isEmpty ? "Agent 进程已退出 (code \(code))" : tail))
            await exitHandler?(code, tail)

        default:
            break
        }
    }

    private func processSessionUpdate(_ update: ACPSessionUpdate) async {
        switch update {
        case .agentMessageChunk(let text, _):
            activeAssistantText += text
            await activeTurnEventHandler?(.assistantDelta(text))

        case .agentThoughtChunk(let text):
            activeThoughtText += text
            await activeTurnEventHandler?(.thoughtDelta(text))

        case .toolCall(let incoming):
            var merged: ACPToolCallState
            if var prev = activeToolCalls[incoming.toolCallID] {
                let isGenericIncomingTitle = incoming.title.isEmpty || incoming.title == "other" || incoming.title == "Tool"
                if !isGenericIncomingTitle {
                    prev.title = incoming.title
                } else if prev.title.isEmpty || prev.title == "other" {
                    prev.title = incoming.title
                }
                if incoming.kind != "other" { prev.kind = incoming.kind }
                prev.status = incoming.status
                if !incoming.detail.isEmpty {
                    if prev.detail.isEmpty || incoming.detail.hasPrefix(prev.detail) {
                        prev.detail = incoming.detail
                    } else if !prev.detail.contains(incoming.detail) {
                        prev.detail = "\(prev.detail)\n\(incoming.detail)"
                    }
                }
                if let c = incoming.command { prev.command = c }
                if !incoming.filePaths.isEmpty { prev.filePaths = incoming.filePaths }
                merged = prev
            } else {
                activeToolCallOrder.append(incoming.toolCallID)
                merged = incoming
            }
            activeToolCalls[incoming.toolCallID] = merged
            await activeTurnEventHandler?(.toolCallUpdated(merged))

        case .plan(let entries):
            await activeTurnEventHandler?(.planUpdated(entries))

        case .configOptions(let opts):
            applyConfigOptions(opts)
            await activeTurnEventHandler?(.configOptionsUpdated(opts))

        case .modeChanged(let modeID):
            self.currentModeID = modeID

        case .notice(_, let title, let description):
            let text = description.map { "\(title): \($0)" } ?? title
            await activeTurnEventHandler?(.notice(text))
        }
    }

    private func handleInboundRequest(id: ACPJSONRPCID, method: String, params: JSONValue?) async {
        if method == "session/request_permission", let params, let req = ACPWireParser.parsePermissionRequest(params) {
            let selectedOptionID: String?
            if let handler = permissionHandler {
                selectedOptionID = await handler(req)
            } else {
                selectedOptionID = req.options.first(where: { $0.kind == "allow_once" || $0.kind == "allow_always" })?.optionID
            }

            let outcome: JSONValue
            if let optionID = selectedOptionID {
                outcome = .object([
                    "outcome": .string("selected"),
                    "optionId": .string(optionID),
                ])
            } else {
                outcome = .object(["outcome": .string("cancelled")])
            }
            let reply = ACPWireMessage(id: id, result: .object(["outcome": outcome]))
            try? await sendWireMessage(reply)
            return
        }

        let errReply = ACPWireMessage(
            id: id,
            error: RPCErrorPayload(code: ACPErrorCode.methodNotFound.rawValue, message: "Unsupported client method: \(method)")
        )
        try? await sendWireMessage(errReply)
    }

    private func handleTransportClosed(error: Error?) async {
        let tail = stderrSummary()
        let reason: String
        if !tail.isEmpty {
            reason = tail
        } else if let error {
            reason = error.localizedDescription
        } else {
            reason = "Agent 连接已关闭"
        }
        finishBridgeOpen(.failure(ACPClientError.spawnFailed(reason)))
        failAllPending(ACPClientError.disconnected(reason))
        if !isClosed {
            isClosed = true
            await exitHandler?(-1, reason)
        }
    }

    private func failPending(id: ACPJSONRPCID, error: Error) {
        pendingTimeouts.removeValue(forKey: id)?.cancel()
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func failAllPending(_ error: Error) {
        for (_, t) in pendingTimeouts { t.cancel() }
        pendingTimeouts.removeAll()
        let all = pendingRequests
        pendingRequests.removeAll()
        for (_, cont) in all {
            cont.resume(throwing: error)
        }
    }

    private func applyConfigOptions(_ opts: [ACPConfigOption]) {
        self.configOptions = opts
        if let modelOpt = opts.first(where: { $0.category == "model" || $0.id == "model" }) {
            if !modelOpt.options.isEmpty { self.availableModels = modelOpt.options }
            if !modelOpt.currentValue.isEmpty { self.currentModelID = modelOpt.currentValue }
        }
        if let effortOpt = opts.first(where: {
            let cat = ($0.category ?? "").lowercased()
            let id = $0.id.lowercased()
            return cat == "thought_level" || cat == "reasoning_effort" || cat == "thinking" ||
                   id.contains("effort") || id.contains("thought") || id.contains("thinking")
        }) {
            self.availableEfforts = effortOpt.options
        }
    }

    private func resolveChoiceValue(_ requested: String, in choices: [ACPSelectChoice]) -> String? {
        if let exact = choices.first(where: { $0.value == requested }) { return exact.value }
        let low = requested.lowercased()
        if let ci = choices.first(where: { $0.value.lowercased() == low || $0.name.lowercased() == low }) {
            return ci.value
        }
        return choices.first(where: { $0.name.lowercased().contains(low) || $0.value.lowercased().contains(low) })?.value
    }

    private func stderrSummary() -> String {
        stderrLines.suffix(6).joined(separator: " | ")
    }

    private static func isAuthRequiredError(_ error: ACPClientError) -> Bool {
        if case .rpcError(let code, let message) = error {
            if code == -32000 { return true }
            let low = message.lowercased()
            if low.contains("no browser is available") || low.contains("not authenticated") || low.contains("sign in") {
                return true
            }
        }
        return false
    }
}
