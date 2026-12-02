import XCTest
@testable import MobileCodeCore

private actor MockGuestBus: GuestBusProtocol {
    var calls: [(method: String, params: JSONValue?)] = []
    var writtenPTY: [String] = []
    var nextPID = 1000
    var execHandler: (@Sendable (ExecRunParams) -> ExecRunResult)?

    func setExecHandler(_ handler: @escaping @Sendable (ExecRunParams) -> ExecRunResult) {
        self.execHandler = handler
    }

    func ptyOutputStream() async -> AsyncStream<Data> {
        AsyncStream { _ in }
    }

    func writePTYInput(_ data: Data) async throws {
        if let s = String(data: data, encoding: .utf8) {
            writtenPTY.append(s)
        }
    }

    func call<Params: Encodable, Result: Decodable>(
        method: String,
        params: Params?,
        timeoutSeconds: TimeInterval
    ) async throws -> Result {
        let jsonParams = try params.map { try JSONValue.from($0) }
        calls.append((method, jsonParams))

        switch method {
        case ACPMethod.processSpawn:
            let p = try jsonParams!.decode(ProcessSpawnParams.self)
            nextPID += 1
            let res = ProcessSpawnResult(sessionID: p.sessionID, pid: nextPID, state: "running")
            return try JSONValue.from(res).decode(Result.self)

        case ACPMethod.execRun:
            let p = try jsonParams!.decode(ExecRunParams.self)
            let res = execHandler?(p) ?? ExecRunResult(
                execID: p.execID,
                exitCode: 0,
                stdout: "ok",
                stderr: "",
                durationMs: 5,
                timedOut: false
            )
            return try JSONValue.from(res).decode(Result.self)

        default:
            return try JSONValue.object(["ok": .bool(true)]).decode(Result.self)
        }
    }

    func notificationStream() async -> AsyncStream<RPCMessage> {
        AsyncStream { _ in }
    }

    func setInboundRequestHandler(_ handler: @escaping @Sendable (RPCMessage) async -> RPCMessage) async {}
}

private final class MockNotificationDispatcher: LocalNotificationDispatcher, @unchecked Sendable {
    var dispatched: [RecallNotificationPayload] = []
    func requestAuthorization() async -> Bool { true }
    func dispatch(_ payload: RecallNotificationPayload) async {
        dispatched.append(payload)
    }
}

private final class ScriptedNativeLLMTransport: NativeLLMTransport, @unchecked Sendable {
    private var responses: [NativeLLMResponse]
    init(responses: [NativeLLMResponse]) {
        self.responses = responses
    }
    func complete(config: NativeAgentConfig, messages: [NativeChatMessage], tools: [JSONValue]) async throws -> NativeLLMResponse {
        guard !responses.isEmpty else {
            return NativeLLMResponse(content: "Done.")
        }
        return responses.removeFirst()
    }
}

final class Layer4ControlPlaneTests: XCTestCase {
    func testRestrictedActiveHarnessSchedulerFreezeAndMemoryBudgetWarnings() async throws {
        let bus = MockGuestBus()
        let scheduler = HarnessScheduler(bus: bus, maxActiveHarnesses: 1, vmMemoryLimitMB: 512)

        // Check memory budget assessments across concurrency caps
        let safeBudget = await scheduler.assessMemoryBudget(forLimit: 1)
        XCTAssertEqual(safeBudget.warningLevel, .safe)
        XCTAssertNil(safeBudget.warningMessage)

        let cautionBudget = await scheduler.assessMemoryBudget(forLimit: 2)
        XCTAssertEqual(cautionBudget.warningLevel, .caution)
        XCTAssertNotNil(cautionBudget.warningMessage)

        let dangerBudget = await scheduler.assessMemoryBudget(forLimit: 3)
        XCTAssertEqual(dangerBudget.warningLevel, .danger)
        XCTAssertNotNil(dangerBudget.warningMessage)

        // Activate session 1 (Claude Code)
        let (slot1, evicted1) = try await scheduler.activateHarness(
            sessionID: "s1",
            provider: .claudeCode,
            guestCwd: "/workspace/repo"
        )
        XCTAssertEqual(slot1.state, .active)
        XCTAssertTrue(evicted1.isEmpty)

        // Activate session 2 (Codex) -> MUST SIGSTOP freeze session 1 because maxActiveHarnesses == 1
        let (slot2, evicted2) = try await scheduler.activateHarness(
            sessionID: "s2",
            provider: .codex,
            guestCwd: "/workspace/repo2"
        )
        XCTAssertEqual(slot2.state, .active)
        XCTAssertEqual(evicted2, ["s1"])

        let s1After = await scheduler.slot(for: "s1")
        XCTAssertEqual(s1After?.state, .frozen)

        // Switch back to session 1 -> MUST freeze session 2 and SIGCONT resume session 1
        let (slot1Resumed, evicted3) = try await scheduler.activateHarness(
            sessionID: "s1",
            provider: .claudeCode,
            guestCwd: "/workspace/repo"
        )
        XCTAssertEqual(slot1Resumed.state, .active)
        XCTAssertEqual(evicted3, ["s2"])

        let recordedMethods = await bus.calls.map(\.method)
        XCTAssertTrue(recordedMethods.contains(ACPMethod.processFreeze))
        XCTAssertTrue(recordedMethods.contains(ACPMethod.processResume))

        // Default concurrency cap is 4; values > 8 normalize to unrestricted (0) with zero evictions.
        let largeVM = HarnessScheduler(bus: bus, vmMemoryLimitMB: 4096)
        let defaultCap = await largeVM.maxActiveHarnesses
        XCTAssertEqual(defaultCap, 4)
        let largeSafe4 = await largeVM.assessMemoryBudget(forLimit: 4)
        XCTAssertEqual(largeSafe4.warningLevel, .safe)
        let largeSafe8 = await largeVM.assessMemoryBudget(forLimit: 8)
        XCTAssertEqual(largeSafe8.warningLevel, .safe)

        let unres = await largeVM.updateMaxActiveHarnesses(9)
        XCTAssertTrue(unres.isUnrestricted)
        XCTAssertEqual(unres.maxActiveHarnesses, HarnessScheduler.unrestricted)
        for i in 1...10 {
            let (_, ev) = try await largeVM.activateHarness(
                sessionID: "unres-\(i)",
                provider: .claudeCode,
                guestCwd: "/workspace/repo"
            )
            XCTAssertTrue(ev.isEmpty, "Unrestricted mode must never evict active sessions")
        }
    }

    func testApprovalGatewayPoliciesAndBackgroundNotification() async {
        let notifs = MockNotificationDispatcher()
        let gateway = ApprovalGateway(policy: .balanced, notifications: notifs)

        // Low-risk read command auto-approved in .balanced mode
        let safeDecision = await gateway.evaluate(ApprovalRequestPayload(
            requestID: "r1",
            sessionID: "s1",
            actionType: "shell_exec",
            command: "git status"
        ))
        XCTAssertTrue(safeDecision.approved)

        // High-risk command in background suspends & dispatches local notification until resolved
        await gateway.setAppInBackground(true)
        let pendingTask = Task {
            await gateway.evaluate(ApprovalRequestPayload(
                requestID: "r2",
                sessionID: "s1",
                actionType: "shell_exec",
                command: "rm -rf /"
            ), timeoutSeconds: 5)
        }

        // Wait briefly for pending approval registration
        try? await Task.sleep(nanoseconds: 50_000_000)
        let pendingList = await gateway.currentPendingApprovals()
        XCTAssertEqual(pendingList.count, 1)
        XCTAssertEqual(pendingList[0].riskLevel, .critical)
        XCTAssertEqual(notifs.dispatched.first?.kind, .approvalRequired)

        // Even under .autoAccept, critical commands still require confirmation
        await gateway.setPolicy(.autoAccept)
        let resolved = await gateway.resolve(requestID: "r2", approved: false, reason: "Blocked by user")
        XCTAssertTrue(resolved)

        let decision = await pendingTask.value
        XCTAssertFalse(decision.approved)
    }

    func testGitWorktreeIsolationDiffParsingAndCrossProviderHandoff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mc-git-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("demo-app")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Initialize a real temporary Git repo
        try runGit(in: repo, ["init", "-b", "main"])
        try runGit(in: repo, ["config", "user.email", "dev@mobilecode.local"])
        try runGit(in: repo, ["config", "user.name", "MobileCode"])
        let appFile = repo.appendingPathComponent("app.py")
        try "print('v1')\n".write(to: appFile, atomically: true, encoding: .utf8)
        try runGit(in: repo, ["add", "."])
        try runGit(in: repo, ["commit", "-m", "initial"])

        let bus = MockGuestBus()
        let scheduler = HarnessScheduler(bus: bus, maxActiveHarnesses: 1)
        let worktrees = GitWorktreeManager(workspacesRootURL: root)
        let approvals = ApprovalGateway(policy: .autoAccept)
        let nativeEngine = NativeAgentEngine(
            bus: bus,
            approvalGateway: approvals,
            transport: ScriptedNativeLLMTransport(responses: [
                NativeLLMResponse(content: "Continuing seamlessly on native engine!")
            ])
        )

        let controlPlane = AgentControlPlane(
            bus: bus,
            scheduler: scheduler,
            worktrees: worktrees,
            approvals: approvals,
            nativeEngine: nativeEngine
        )
        await controlPlane.setDefaultNativeConfig(NativeAgentConfig.deepSeek(apiKey: "test-key"))

        // 1. Create isolated worktree session on OpenAI Codex
        var session = try await controlPlane.createSession(
            title: "Refactor auth",
            repositoryHostURL: repo,
            provider: .codex,
            modelID: "gpt-5-codex"
        )
        XCTAssertTrue(session.guestWorktreePath.hasPrefix("/workspace/.worktrees/"))
        XCTAssertTrue(session.gitBranch.hasPrefix("mobilecode/"))

        // Modify a file inside the isolated worktree (zero-copy host FS)
        let wtAppFile = URL(fileURLWithPath: session.worktreePath).appendingPathComponent("app.py")
        try "print('v2 - refactored')\nprint('done')\n".write(to: wtAppFile, atomically: true, encoding: .utf8)

        // Verify structured diff parsing
        let diffs = try await controlPlane.diffForSession(session.id)
        XCTAssertEqual(diffs.count, 1)
        XCTAssertEqual(diffs[0].displayPath, "app.py")
        XCTAssertEqual(diffs[0].additions, 2)
        XCTAssertEqual(diffs[0].deletions, 1)

        // 2. Seamlessly hand off same session from Codex (OpenAI) -> Claude Code (Anthropic)
        session = try await controlPlane.sendUserPrompt("Start refactoring auth module", to: session.id)
        let (handedToClaude, packet1) = try await controlPlane.handoffSession(
            session.id,
            to: .claudeCode,
            targetModelID: "claude-sonnet-4-6",
            note: "Finish edge cases and add tests"
        )
        XCTAssertEqual(handedToClaude.activeProvider, .claudeCode)
        XCTAssertEqual(handedToClaude.worktreePath, session.worktreePath)
        XCTAssertEqual(handedToClaude.handoffHistory.count, 1)
        XCTAssertTrue(packet1.renderedBootstrapPrompt.contains("app.py"))
        XCTAssertTrue(packet1.renderedBootstrapPrompt.contains("Finish edge cases"))

        // 3. Hand off again from Claude Code -> Native Swift API Engine (Gemini/DeepSeek)
        let (handedToNative, _) = try await controlPlane.handoffSession(
            session.id,
            to: .nativeAPI,
            targetModelID: "deepseek-chat"
        )
        XCTAssertEqual(handedToNative.activeProvider, .nativeAPI)
        XCTAssertEqual(handedToNative.handoffHistory.count, 2)

        let updated = try await controlPlane.sendUserPrompt("Summarize changes", to: session.id)
        XCTAssertEqual(updated.messages.last?.content, "Continuing seamlessly on native engine!")

        try await controlPlane.closeSession(session.id, removeWorktree: true)
    }

    func testNativeAgentEngineZeroContainerToolLoop() async throws {
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("mc-native-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ws) }

        let bus = MockGuestBus()
        await bus.setExecHandler { params in
            ExecRunResult(
                execID: params.execID,
                exitCode: 0,
                stdout: "All 12 tests passed",
                stderr: "",
                durationMs: 42,
                timedOut: false
            )
        }

        let approvals = ApprovalGateway(policy: .autoAccept)
        let transport = ScriptedNativeLLMTransport(responses: [
            NativeLLMResponse(
                content: "Writing helper script and running tests.",
                toolCalls: [
                    NativeToolCall(id: "tc1", name: "write_file", argumentsJSON: #"{"path":"hello.txt","content":"hello native"}"#),
                    NativeToolCall(id: "tc2", name: "run_shell", argumentsJSON: #"{"command":"pytest"}"#),
                ]
            ),
            NativeLLMResponse(content: "Wrote hello.txt and all 12 tests passed!"),
        ])

        let engine = NativeAgentEngine(bus: bus, approvalGateway: approvals, transport: transport)
        let session = AgentSession(
            id: "sess-native",
            title: "Quick fix",
            repositoryPath: ws.path,
            worktreePath: ws.path,
            guestWorktreePath: "/workspace",
            gitBranch: "main",
            activeProvider: .nativeAPI
        )

        let msgs = try await engine.runTurn(
            session: session,
            userPrompt: "Create hello.txt and run pytest",
            config: NativeAgentConfig.deepSeek(apiKey: "sk-test")
        )

        // Verify zero-copy file was written directly on host FS
        let written = try String(contentsOf: ws.appendingPathComponent("hello.txt"), encoding: .utf8)
        XCTAssertEqual(written, "hello native")

        // Verify Channel 1 exec.run was invoked directly (no process.spawn!)
        let calledMethods = await bus.calls.map(\.method)
        XCTAssertEqual(calledMethods, [ACPMethod.execRun])
        XCTAssertEqual(msgs.last?.content, "Wrote hello.txt and all 12 tests passed!")
    }

    private func runGit(in dir: URL, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.currentDirectoryURL = dir
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
    }
}
