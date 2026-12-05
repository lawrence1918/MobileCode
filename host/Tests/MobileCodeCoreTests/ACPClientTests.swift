import XCTest
@testable import MobileCodeCore

private actor InMemoryACPTransport: ACPTransport {
    private let incomingContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let incomingStream: AsyncThrowingStream<Data, Error>
    private let onSend: @Sendable (Data, InMemoryACPTransport) async -> Void
    private var closed = false

    init(onSend: @escaping @Sendable (Data, InMemoryACPTransport) async -> Void) {
        var cont: AsyncThrowingStream<Data, Error>.Continuation!
        self.incomingStream = AsyncThrowingStream { cont = $0 }
        self.incomingContinuation = cont
        self.onSend = onSend
    }

    func sendLine(_ data: Data) async throws {
        guard !closed else { throw ACPClientError.disconnected("closed") }
        await onSend(data, self)
    }

    nonisolated func incomingLines() -> AsyncThrowingStream<Data, Error> {
        incomingStream
    }

    func pushJSON(_ obj: [String: JSONValue]) throws {
        let data = try JSONEncoder().encode(JSONValue.object(obj))
        incomingContinuation.yield(data)
    }

    func close() async {
        guard !closed else { return }
        closed = true
        incomingContinuation.finish()
    }
}

private actor MockACPTransportFactory: ACPTransportFactory {
    private let builder: @Sendable (ACPLaunchConfig) -> ACPTransport
    var signals: [(String, String)] = []

    init(builder: @escaping @Sendable (ACPLaunchConfig) -> ACPTransport) {
        self.builder = builder
    }

    func openTransport(for config: ACPLaunchConfig) async throws -> (transport: ACPTransport, bridgeToken: String?) {
        (builder(config), nil)
    }

    func signalSession(_ sessionID: String, signal: String) async throws {
        signals.append((sessionID, signal))
    }
}

private actor DummyGuestBus: GuestBusProtocol {
    func ptyOutputStream() async -> AsyncStream<Data> { AsyncStream { _ in } }
    func writePTYInput(_ data: Data) async throws {}
    func call<Params: Encodable, Result: Decodable>(method: String, params: Params?, timeoutSeconds: TimeInterval) async throws -> Result {
        try JSONValue.object(["ok": .bool(true)]).decode(Result.self)
    }
    func notificationStream() async -> AsyncStream<RPCMessage> { AsyncStream { _ in } }
    func setInboundRequestHandler(_ handler: @escaping @Sendable (RPCMessage) async -> RPCMessage) async {}
}

final class ACPClientTests: XCTestCase {
    func testACPHandshakeStreamingToolCallsAndPermissionApproval() async throws {
        let recordedMethods = LockedArray<String>()
        let permAnswered = LockedArray<String>()

        let factory = MockACPTransportFactory { _ in
            InMemoryACPTransport { data, transport in
                guard let msg = try? JSONDecoder().decode(ACPWireMessage.self, from: data) else { return }
                if let method = msg.method {
                    recordedMethods.append(method)
                }

                // Host reply to our permission request
                if msg.isResponse, msg.id == .string("perm-1") {
                    let chosen = msg.result?["outcome"]?["optionId"]?.stringValue ?? ""
                    permAnswered.append(chosen)
                    // Finish tool call & stream assistant text chunks
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "method": .string("session/update"),
                        "params": .object([
                            "sessionId": .string("acp-sess-1"),
                            "update": .object([
                                "sessionUpdate": .string("tool_call_update"),
                                "toolCallId": .string("tc-1"),
                                "status": .string("completed"),
                                "rawOutput": .string("hello.txt written"),
                            ]),
                        ]),
                    ])
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "method": .string("session/update"),
                        "params": .object([
                            "sessionId": .string("acp-sess-1"),
                            "update": .object([
                                "sessionUpdate": .string("agent_message_chunk"),
                                "content": .object(["type": .string("text"), "text": .string("Done! ")]),
                            ]),
                        ]),
                    ])
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "method": .string("session/update"),
                        "params": .object([
                            "sessionId": .string("acp-sess-1"),
                            "update": .object([
                                "sessionUpdate": .string("agent_message_chunk"),
                                "content": .object(["type": .string("text"), "text": .string("Created hello.txt.")]),
                            ]),
                        ]),
                    ])
                    // Resolve the pending prompt request (id 5: init=1, auth=2, new=3, setModel=4, prompt=5)
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(5),
                        "result": .object(["stopReason": .string("end_turn")]),
                    ])
                    return
                }

                guard let id = msg.id, let method = msg.method else { return }
                switch method {
                case "initialize":
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 1),
                        "result": .object([
                            "protocolVersion": .int(2),
                            "agentInfo": .object(["name": .string("agy"), "version": .string("1.5.22")]),
                            "authMethods": .array([.object(["id": .string("oauth-personal"), "name": .string("Google")])]),
                        ]),
                    ])
                case "authenticate":
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 2),
                        "result": .object([:]),
                    ])
                case "session/new":
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 3),
                        "result": .object([
                            "sessionId": .string("acp-sess-1"),
                            "configOptions": .array([
                                .object([
                                    "id": .string("model"),
                                    "name": .string("Model"),
                                    "category": .string("model"),
                                    "type": .string("select"),
                                    "currentValue": .string("gemini-4-neon"),
                                    "options": .array([
                                        .object(["value": .string("gemini-4-neon"), "name": .string("Gemini 4 Neon")]),
                                        .object(["value": .string("gemini-3.8-flash"), "name": .string("Gemini 3.8 Flash")]),
                                    ]),
                                ]),
                            ]),
                        ]),
                    ])
                case "session/set_config_option":
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 4),
                        "result": .object(["configOptions": .array([])]),
                    ])
                case "session/prompt":
                    // Emit thought chunk, tool call, then ask permission before finishing!
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "method": .string("session/update"),
                        "params": .object([
                            "sessionId": .string("acp-sess-1"),
                            "update": .object([
                                "sessionUpdate": .string("agent_thought_chunk"),
                                "content": .object(["type": .string("text"), "text": .string("Planning edit...")]),
                            ]),
                        ]),
                    ])
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "method": .string("session/update"),
                        "params": .object([
                            "sessionId": .string("acp-sess-1"),
                            "update": .object([
                                "sessionUpdate": .string("tool_call"),
                                "toolCallId": .string("tc-1"),
                                "title": .string("Write hello.txt"),
                                "kind": .string("edit"),
                                "status": .string("in_progress"),
                                "rawInput": .object(["path": .string("/workspace/hello.txt")]),
                            ]),
                        ]),
                    ])
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .string("perm-1"),
                        "method": .string("session/request_permission"),
                        "params": .object([
                            "sessionId": .string("acp-sess-1"),
                            "toolCall": .object([
                                "toolCallId": .string("tc-1"),
                                "title": .string("Write hello.txt"),
                                "kind": .string("edit"),
                                "rawInput": .object(["path": .string("/workspace/hello.txt")]),
                            ]),
                            "options": .array([
                                .object(["optionId": .string("allow_once"), "name": .string("Allow once"), "kind": .string("allow_once")]),
                                .object(["optionId": .string("reject_once"), "name": .string("Deny"), "kind": .string("reject_once")]),
                            ]),
                        ]),
                    ])
                default:
                    break
                }
            }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mc-acp-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bus = DummyGuestBus()
        let approvals = ApprovalGateway(policy: .autoAccept)
        let acpManager = ACPSessionManager(transportFactory: factory, approvals: approvals)
        let scheduler = HarnessScheduler(bus: bus, maxActiveHarnesses: 1, acpManager: acpManager)
        let worktrees = GitWorktreeManager(workspacesRootURL: root)
        let nativeEngine = NativeAgentEngine(bus: bus, approvalGateway: approvals)
        let cp = AgentControlPlane(
            bus: bus,
            scheduler: scheduler,
            worktrees: worktrees,
            approvals: approvals,
            nativeEngine: nativeEngine,
            acpManager: acpManager
        )

        let events = LockedArray<ACPTurnEvent>()
        let stream = await cp.eventStream()
        let sub = Task {
            for await ev in stream {
                if case .acpTurnEvent(_, let e) = ev { events.append(e) }
            }
        }
        defer { sub.cancel() }

        let session = try await cp.createSession(
            title: "ACP Test",
            repositoryHostURL: repo,
            provider: .antigravity,
            modelID: "Gemini 3.8 Flash",
            useIsolatedWorktree: false
        )
        let active = try await cp.activateSession(session.id)
        XCTAssertEqual(active.runtimeState, .active)

        let liveModels = await cp.availableModels(for: session.id)
        XCTAssertEqual(liveModels.map(\.value), ["gemini-4-neon", "gemini-3.8-flash"])

        let updated = try await cp.sendUserPrompt("Create hello.txt", to: session.id)
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(permAnswered.snapshot(), ["allow_once"])
        XCTAssertEqual(updated.messages.last?.role, .assistant)
        XCTAssertEqual(updated.messages.last?.content, "Done! Created hello.txt.")
        XCTAssertTrue(updated.messages.contains { $0.role == .tool && $0.toolName == "Write hello.txt" })

        let streamed = events.snapshot()
        XCTAssertTrue(streamed.contains(.thoughtDelta("Planning edit...")))
        XCTAssertTrue(streamed.contains(.assistantDelta("Done! ")))
        XCTAssertTrue(streamed.contains(.assistantDelta("Created hello.txt.")))

        let methods = recordedMethods.snapshot()
        XCTAssertTrue(methods.contains("initialize"))
        XCTAssertTrue(methods.contains("authenticate"))
        XCTAssertTrue(methods.contains("session/new"))
        XCTAssertTrue(methods.contains("session/set_config_option"))
        XCTAssertTrue(methods.contains("session/prompt"))

        try await cp.closeSession(session.id)
    }

    func testACPInitializeV2FallsBackToV1() async throws {
        let versionsSeen = LockedArray<Int>()
        let transport = InMemoryACPTransport { data, t in
            guard let msg = try? JSONDecoder().decode(ACPWireMessage.self, from: data),
                  let id = msg.id, let method = msg.method else { return }
            if method == "initialize" {
                let v = msg.params?["protocolVersion"]?.intValue ?? 0
                versionsSeen.append(v)
                if v == 2 {
                    try? await t.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 1),
                        "error": .object(["code": .int(-32602), "message": .string("Only protocol v1 supported")]),
                    ])
                } else {
                    try? await t.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 2),
                        "result": .object(["protocolVersion": .int(1), "agentInfo": .object(["name": .string("v1-agent")])]),
                    ])
                }
            } else if method == "session/new" {
                try? await t.pushJSON([
                    "jsonrpc": .string("2.0"),
                    "id": .int(Int64(id.description) ?? 3),
                    "result": .object(["sessionId": .string("v1-sess")]),
                ])
            }
        }

        let client = ACPSessionClient(
            transport: transport,
            config: ACPLaunchConfig(sessionID: "s-v1", provider: .openCode, command: "opencode", args: ["acp"], cwd: "/workspace")
        )
        let setup = try await client.start()
        XCTAssertEqual(versionsSeen.snapshot(), [2, 1])
        XCTAssertEqual(setup.initialize.protocolVersion, 1)
        XCTAssertEqual(setup.sessionID, "v1-sess")
        await client.close()
    }

    func testEmbeddedNodeACPBridgeSyntaxAndLiveLoopbackRoundTrip() async throws {
        guard let nodePath = findNodeBinary() else {
            throw XCTSkip("node not available on host; skipping live bridge round-trip")
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mc-bridge-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let bridgeFile = tmp.appendingPathComponent("bridge.mjs")
        try ACPGuestBridge.bridgeScriptSource.write(to: bridgeFile, atomically: true, encoding: .utf8)

        // 1. Verify syntax with `node --check`.
        let check = Process()
        check.executableURL = URL(fileURLWithPath: nodePath)
        check.arguments = ["--check", bridgeFile.path]
        let checkErr = Pipe()
        check.standardError = checkErr
        try check.run()
        check.waitUntilExit()
        XCTAssertEqual(check.terminationStatus, 0, String(decoding: checkErr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))

        // 2. Write a minimal mock ACP agent script executed by the real bridge.
        let mockAgent = tmp.appendingPathComponent("mock-acp.mjs")
        try """
        #!/usr/bin/env node
        import readline from 'node:readline';
        const rl = readline.createInterface({ input: process.stdin });
        rl.on('line', (line) => {
          const msg = JSON.parse(line);
          if (msg.method === 'initialize') {
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: 2, agentInfo: { name: 'mock-acp', version: '1.0.0' } } }) + '\\n');
          } else if (msg.method === 'session/new') {
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sessionId: 'live-sess-1' } }) + '\\n');
          } else if (msg.method === 'session/prompt') {
            const text = msg.params.prompt[0].text;
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { sessionId: 'live-sess-1', update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'Echo: ' + text } } } }) + '\\n');
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { stopReason: 'end_turn' } }) + '\\n');
          }
        });
        """.write(to: mockAgent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockAgent.path)

        // 3. Start the real bridge on an ephemeral port and connect via POSIXTCPACPTransport + ACPSessionClient.
        let port = UInt16.random(in: 48200...49200)
        let token = "test-tok-\(UUID().uuidString.prefix(8))"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = [bridgeFile.path]
        var env = ProcessInfo.processInfo.environment
        env["MOBILECODE_ACP_PORT"] = String(port)
        env["MOBILECODE_ACP_TOKEN"] = token
        proc.environment = env
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        try proc.run()
        defer { proc.terminate() }

        // Wait briefly for READY
        var transport: POSIXTCPACPTransport?
        for _ in 0..<30 {
            if let t = try? POSIXTCPACPTransport(host: "127.0.0.1", port: port, connectTimeoutSeconds: 0.5) {
                transport = t
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let connected = try XCTUnwrap(transport, "bridge did not become reachable on port \(port)")

        let client = ACPSessionClient(
            transport: connected,
            config: ACPLaunchConfig(
                sessionID: "live-1",
                provider: .openCode,
                mode: "native-acp",
                command: nodePath,
                args: [mockAgent.path],
                cwd: tmp.path,
                bridgeToken: token
            )
        )
        let setup = try await client.start()
        XCTAssertEqual(setup.sessionID, "live-sess-1")
        let pid = await client.guestPID
        XCTAssertNotNil(pid)

        let streamed = LockedArray<String>()
        let res = try await client.sendPrompt("hello world") { evt in
            if case .assistantDelta(let chunk) = evt { streamed.append(chunk) }
        }
        XCTAssertEqual(res.assistantText, "Echo: hello world")
        XCTAssertEqual(streamed.snapshot(), ["Echo: hello world"])
        await client.close()
    }

    func testT3CodeRuntimeModesAndSessionGrants() async {
        let gateway = ApprovalGateway(policy: .supervised, runtimeMode: .approvalRequired)
        let sid = "sess-perm"
        let cwd = "/workspace/demo"
        let opts = [
            ACPPermissionOption(optionID: "once", name: "Allow once", kind: "allow_once"),
            ACPPermissionOption(optionID: "always", name: "Allow always", kind: "allow_always"),
            ACPPermissionOption(optionID: "deny", name: "Deny", kind: "reject_once"),
        ]

        // 1. Reads always auto-allow even in approvalRequired.
        let readReq = ACPPermissionRequest(sessionID: sid, toolCallID: "r1", title: "Read file", kind: "read", filePath: "/workspace/demo/README.md", options: opts)
        let readOpt = await ACPSessionManager.evaluatePermission(readReq, sessionID: sid, cwd: cwd, gateway: gateway)
        XCTAssertEqual(readOpt, "once")

        // 2. autoAcceptEdits auto-allows in-workspace edits, blocks path traversal / sensitive files.
        await gateway.setRuntimeMode(.autoAcceptEdits, forSession: sid)
        let wsEdit = ACPPermissionRequest(sessionID: sid, toolCallID: "e1", title: "Edit file", kind: "edit", filePath: "/workspace/demo/src/app.swift", options: opts)
        let wsEditOpt = await ACPSessionManager.evaluatePermission(wsEdit, sessionID: sid, cwd: cwd, gateway: gateway)
        XCTAssertEqual(wsEditOpt, "once")
        XCTAssertFalse(ApprovalGateway.isPathWithinWorkspace("/workspace/demo/../../etc/passwd", cwd: cwd))
        XCTAssertFalse(ApprovalGateway.isPathWithinWorkspace("/workspace/demo/.env", cwd: cwd))

        // 3. fullAccess auto-allows regular shell execution without prompting.
        await gateway.setRuntimeMode(.fullAccess, forSession: sid)
        let shReq = ACPPermissionRequest(sessionID: sid, toolCallID: "s1", title: "Run build", kind: "execute", command: "npm run build", options: opts)
        let shOpt = await ACPSessionManager.evaluatePermission(shReq, sessionID: sid, cwd: cwd, gateway: gateway)
        XCTAssertEqual(shOpt, "once")

        // 4. Switching back to approvalRequired + approving with rememberForSession grants subsequent shell_exec.
        await gateway.setRuntimeMode(.approvalRequired, forSession: sid)
        let evalTask = Task {
            await ACPSessionManager.evaluatePermission(shReq, sessionID: sid, cwd: cwd, gateway: gateway)
        }
        var pendingID: String?
        for _ in 0..<40 {
            let list = await gateway.currentPendingApprovals()
            if let first = list.first { pendingID = first.id; break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNotNil(pendingID)
        if let pid = pendingID {
            await gateway.resolve(requestID: pid, approved: true, rememberForSession: true)
        }
        let firstResult = await evalTask.value
        XCTAssertEqual(firstResult, "always")

        // Second identical shell_exec auto-approves immediately via session grant.
        let secondResult = await ACPSessionManager.evaluatePermission(shReq, sessionID: sid, cwd: cwd, gateway: gateway)
        XCTAssertEqual(secondResult, "always")
    }

    func testDeepSeekHarnessSupportsModelAndEffortConfigOptions() {
        XCTAssertTrue(AgentProviderKind.deepSeekHarness.supportsModelFlag)
        XCTAssertEqual(AgentProviderKind.deepSeekHarness.supportedEfforts, ["off", "low", "high", "max"])

        let dshConfigRaw: JSONValue = .array([
            .object([
                "id": .string("model"),
                "name": .string("Model"),
                "category": .string("model"),
                "type": .string("select"),
                "currentValue": .string("[\"deepseek-official\",\"deepseek-v4-pro\"]"),
                "options": .array([
                    .object([
                        "group": .string("deepseek-official"),
                        "name": .string("deepseek-official"),
                        "options": .array([
                            .object(["value": .string("[\"deepseek-official\",\"deepseek-v4-pro\"]"), "name": .string("deepseek-v4-pro")]),
                            .object(["value": .string("[\"deepseek-official\",\"deepseek-flash\"]"), "name": .string("deepseek-flash")]),
                        ]),
                    ]),
                ]),
            ]),
            .object([
                "id": .string("reasoning_effort"),
                "name": .string("Reasoning effort"),
                "category": .string("thought_level"),
                "type": .string("select"),
                "currentValue": .string("high"),
                "options": .array([
                    .object(["value": .string("off"), "name": .string("Off")]),
                    .object(["value": .string("low"), "name": .string("Low")]),
                    .object(["value": .string("high"), "name": .string("High")]),
                    .object(["value": .string("max"), "name": .string("Max")]),
                ]),
            ]),
        ])
        let parsed = ACPWireParser.parseConfigOptions(dshConfigRaw)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].options.map(\.name), ["deepseek-v4-pro", "deepseek-flash"])
        XCTAssertEqual(parsed[1].id, "reasoning_effort")
        XCTAssertEqual(parsed[1].options.map(\.value), ["off", "low", "high", "max"])
    }

    func testCloseSessionForceKillsGuestProcessAndUnblocksPendingApproval() async throws {
        let factory = MockACPTransportFactory { _ in
            InMemoryACPTransport { data, transport in
                guard let msg = try? JSONDecoder().decode(ACPWireMessage.self, from: data),
                      let id = msg.id, let method = msg.method else { return }
                switch method {
                case "initialize":
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 1),
                        "result": .object(["protocolVersion": .int(2), "agentInfo": .object(["name": .string("hang-agent")])]),
                    ])
                case "session/new":
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 2),
                        "result": .object(["sessionId": .string("hang-sess-1")]),
                    ])
                default:
                    break
                }
            }
        }

        let bus = DummyGuestBus()
        let approvals = ApprovalGateway(policy: .supervised, runtimeMode: .approvalRequired)
        let manager = ACPSessionManager(transportFactory: factory, approvals: approvals)
        let scheduler = HarnessScheduler(bus: bus, maxActiveHarnesses: 1, vmMemoryLimitMB: 1024, acpManager: manager)
        let workspaceRoot = FileManager.default.temporaryDirectory.appendingPathComponent("mc-close-test-\(UUID().uuidString)")
        let repo = workspaceRoot.appendingPathComponent("demo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspaceRoot) }

        let cp = AgentControlPlane(
            bus: bus,
            scheduler: scheduler,
            worktrees: GitWorktreeManager(workspacesRootURL: workspaceRoot),
            approvals: approvals,
            nativeEngine: NativeAgentEngine(bus: bus, approvalGateway: approvals),
            acpManager: manager
        )

        let session = try await cp.createSession(
            title: "Force Close",
            repositoryHostURL: repo,
            provider: .openCode,
            useIsolatedWorktree: false
        )
        _ = try await cp.activateSession(session.id)

        // Start a blocking approval request for this session.
        let blockedApprovalTask = Task {
            await approvals.evaluate(ApprovalRequestPayload(
                requestID: "req-hang-1",
                sessionID: session.id,
                actionType: "shell_exec",
                command: "sleep 999",
                cwd: "/workspace/demo"
            ))
        }
        var sawPending = false
        for _ in 0..<40 {
            if !(await approvals.currentPendingApprovals()).isEmpty {
                sawPending = true
                break
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(sawPending)

        // Closing the session must: (1) unblock & deny pending approvals, (2) explicitly SIGKILL the guest process tree.
        try await cp.closeSession(session.id)

        let decision = await blockedApprovalTask.value
        XCTAssertFalse(decision.approved)
        let remaining = await approvals.currentPendingApprovals()
        XCTAssertTrue(remaining.isEmpty)

        let sentSignals = await factory.signals
        XCTAssertTrue(
            sentSignals.contains { $0.0 == session.id && $0.1 == "SIGKILL" },
            "Expected explicit SIGKILL signal on closeSession, got \(sentSignals)"
        )
    }

    func testSessionPersistenceRestoresAcrossRestartAndInjectsResumeContext() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("mc-persist-test-\(UUID().uuidString)")
        let repo = tmpRoot.appendingPathComponent("demo")
        let storeURL = tmpRoot.appendingPathComponent("sessions.json")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let bus = DummyGuestBus()

        // --- App Run 1: create session, set runtime mode, record conversation ---
        let approvals1 = ApprovalGateway(policy: .supervised, runtimeMode: .approvalRequired)
        let cp1 = AgentControlPlane(
            bus: bus,
            scheduler: HarnessScheduler(bus: bus, maxActiveHarnesses: 1, vmMemoryLimitMB: 1024),
            worktrees: GitWorktreeManager(workspacesRootURL: tmpRoot),
            approvals: approvals1,
            nativeEngine: NativeAgentEngine(bus: bus, approvalGateway: approvals1),
            sessionStoreURL: storeURL
        )

        let created = try await cp1.createSession(
            title: "Persist Me",
            repositoryHostURL: repo,
            provider: .deepSeekHarness,
            modelID: "deepseek-v4-pro",
            reasoningEffort: "high",
            runtimeMode: .autoAcceptEdits,
            useIsolatedWorktree: false
        )
        await cp1.appendCanonicalMessage(
            CanonicalMessage(role: .user, provider: .deepSeekHarness, content: "Implement login screen"),
            to: created.id
        )
        await cp1.appendCanonicalMessage(
            CanonicalMessage(role: .assistant, provider: .deepSeekHarness, content: "Added LoginView.swift"),
            to: created.id
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path))

        // --- App Run 2: brand new control plane restores from sessions.json ---
        let promptsReceived = LockedArray<String>()
        let factory2 = MockACPTransportFactory { _ in
            InMemoryACPTransport { data, transport in
                guard let msg = try? JSONDecoder().decode(ACPWireMessage.self, from: data),
                      let id = msg.id, let method = msg.method else { return }
                switch method {
                case "initialize":
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 1),
                        "result": .object(["protocolVersion": .int(2), "agentInfo": .object(["name": .string("dsh")])]),
                    ])
                case "session/new":
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 2),
                        "result": .object(["sessionId": .string("dsh-resumed-1")]),
                    ])
                case "session/prompt":
                    if let arr = msg.params?["prompt"]?.arrayValue,
                       let text = arr.first?["text"]?.stringValue {
                        promptsReceived.append(text)
                    }
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "method": .string("session/update"),
                        "params": .object([
                            "sessionId": .string("dsh-resumed-1"),
                            "update": .object([
                                "sessionUpdate": .string("agent_message_chunk"),
                                "content": .object(["type": .string("text"), "text": .string("Continuing login work.")]),
                            ]),
                        ]),
                    ])
                    try? await transport.pushJSON([
                        "jsonrpc": .string("2.0"),
                        "id": .int(Int64(id.description) ?? 3),
                        "result": .object(["stopReason": .string("end_turn")]),
                    ])
                default:
                    break
                }
            }
        }

        let approvals2 = ApprovalGateway(policy: .supervised, runtimeMode: .approvalRequired)
        let acpManager2 = ACPSessionManager(transportFactory: factory2, approvals: approvals2)
        let cp2 = AgentControlPlane(
            bus: bus,
            scheduler: HarnessScheduler(bus: bus, maxActiveHarnesses: 1, vmMemoryLimitMB: 1024, acpManager: acpManager2),
            worktrees: GitWorktreeManager(workspacesRootURL: tmpRoot),
            approvals: approvals2,
            nativeEngine: NativeAgentEngine(bus: bus, approvalGateway: approvals2),
            acpManager: acpManager2,
            sessionStoreURL: storeURL
        )

        let restored = await cp2.restorePersistedSessions()
        XCTAssertEqual(restored.sessions.count, 1)
        XCTAssertEqual(restored.focusedSessionID, created.id)
        let s = try XCTUnwrap(restored.sessions.first)
        XCTAssertEqual(s.id, created.id)
        XCTAssertEqual(s.title, "Persist Me")
        XCTAssertEqual(s.activeProvider, .deepSeekHarness)
        XCTAssertEqual(s.activeModelID, "deepseek-v4-pro")
        XCTAssertEqual(s.reasoningEffort, "high")
        XCTAssertEqual(s.runtimeMode, .autoAcceptEdits)
        XCTAssertEqual(s.runtimeState, .idle)
        XCTAssertNil(s.guestPID)
        XCTAssertEqual(s.messages.count, 2)

        let restoredMode = await approvals2.effectiveRuntimeMode(forSession: created.id)
        XCTAssertEqual(restoredMode, .autoAcceptEdits)

        // First prompt on restored session should carry resume history context into the fresh ACP session.
        let afterReply = try await cp2.sendUserPrompt("Now add validation", to: created.id)
        XCTAssertEqual(afterReply.messages.count, 4)
        let sentPrompt = try XCTUnwrap(promptsReceived.snapshot().first)
        XCTAssertTrue(sentPrompt.contains("[MobileCode Session Resumed After App Restart]"))
        XCTAssertTrue(sentPrompt.contains("Implement login screen"))
        XCTAssertTrue(sentPrompt.contains("Now add validation"))

        // Closing the restored session removes it from disk too.
        try await cp2.closeSession(created.id)
        let archiveAfterClose = SessionStore(fileURL: storeURL).load()
        XCTAssertEqual(archiveAfterClose?.sessions.count, 0)
    }

    func testAntigravityMultilineShellToolCallNormalizesTitleAndPreservesDetail() {
        let script = """
        echo "=== stat /workspace ==="
        stat /workspace
        ls -la /workspace | head -n 20
        """
        let params: JSONValue = .object([
            "sessionId": .string("sess-agy"),
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-agy-1"),
                "title": .string(script),
                "kind": .string("execute"),
                "status": .string("in_progress"),
                "rawInput": .object(["CommandLine": .string(script)]),
            ]),
        ])
        guard case .toolCall(let state) = ACPWireParser.parseSessionUpdate(params) else {
            return XCTFail("Expected .toolCall update")
        }
        XCTAssertEqual(state.title, "Shell")
        XCTAssertEqual(state.command, script)
        XCTAssertEqual(state.detail, script)

        // Even when `kind` is "other" and rawInput is omitted, multi-line shell script titles normalize cleanly.
        let otherParams: JSONValue = .object([
            "sessionId": .string("sess-agy"),
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-agy-2"),
                "title": .string("stat /workspace/Test >/dev/null 2>&1 && echo \"ok\"\nstat /workspace/test || echo \"nope\""),
                "kind": .string("other"),
                "status": .string("completed"),
                "rawOutput": .string("ok"),
            ]),
        ])
        guard case .toolCall(let state2) = ACPWireParser.parseSessionUpdate(otherParams) else {
            return XCTFail("Expected second .toolCall update")
        }
        XCTAssertEqual(state2.title, "Shell")
        XCTAssertTrue(state2.detail.contains("stat /workspace/Test"))
        XCTAssertTrue(state2.detail.contains("ok"))
    }

    private func findNodeBinary() -> String? {
        for candidate in ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}

private final class LockedArray<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ v: T) { lock.lock(); items.append(v); lock.unlock() }
    func snapshot() -> [T] { lock.lock(); defer { lock.unlock() }; return items }
}
