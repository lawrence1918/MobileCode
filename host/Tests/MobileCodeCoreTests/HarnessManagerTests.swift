import XCTest
@testable import MobileCodeCore

/// Guest bus double: answers exec.run from a handler, records spawns, and lets tests push
/// PTY output and Channel 1 notifications.
private actor ScriptedGuestBus: GuestBusProtocol {
    var spawns: [ProcessSpawnParams] = []
    var execs: [ExecRunParams] = []
    var kills: [String] = []
    var ptyInput: [String] = []
    var execHandler: @Sendable (ExecRunParams) -> (Int, String) = { _ in (1, "") }
    var onSpawn: (@Sendable (ProcessSpawnParams) -> Void)?
    private var ptyConts: [AsyncStream<Data>.Continuation] = []
    private var noteConts: [AsyncStream<RPCMessage>.Continuation] = []

    func setExecHandler(_ h: @escaping @Sendable (ExecRunParams) -> (Int, String)) { execHandler = h }
    func setOnSpawn(_ h: @escaping @Sendable (ProcessSpawnParams) -> Void) { onSpawn = h }

    func ptyOutputStream() async -> AsyncStream<Data> {
        AsyncStream { ptyConts.append($0) }
    }
    func notificationStream() async -> AsyncStream<RPCMessage> {
        AsyncStream { noteConts.append($0) }
    }
    func writePTYInput(_ data: Data) async throws { ptyInput.append(String(decoding: data, as: UTF8.self)) }
    func setInboundRequestHandler(_ handler: @escaping @Sendable (RPCMessage) async -> RPCMessage) async {}

    func pushPTY(_ s: String) { for c in ptyConts { c.yield(Data(s.utf8)) } }
    func pushNotification(_ method: String, _ params: some Encodable) throws {
        let msg = RPCMessage(method: method, params: try JSONValue.from(params))
        for c in noteConts { c.yield(msg) }
    }

    func call<Params: Encodable, Result: Decodable>(method: String, params: Params?, timeoutSeconds: TimeInterval) async throws -> Result {
        let json = try params.map { try JSONValue.from($0) }
        switch method {
        case ACPMethod.execRun:
            let p = try json!.decode(ExecRunParams.self)
            execs.append(p)
            let (code, out) = execHandler(p)
            return try JSONValue.from(ExecRunResult(execID: p.execID, exitCode: code, stdout: out, stderr: "",
                                                    durationMs: 1, timedOut: false)).decode(Result.self)
        case ACPMethod.processSpawn:
            let p = try json!.decode(ProcessSpawnParams.self)
            spawns.append(p)
            onSpawn?(p)
            return try JSONValue.from(ProcessSpawnResult(sessionID: p.sessionID, pid: 4242, state: "running")).decode(Result.self)
        case ACPMethod.processKill:
            kills.append(try json!.decode(ProcessControlParams.self).sessionID)
            return try JSONValue.from(["ok": true]).decode(Result.self)
        default:
            return try JSONValue.from(["ok": true]).decode(Result.self)
        }
    }
}

final class HarnessManagerTests: XCTestCase {
    func testParsing() {
        let line = "If the browser didn't open, visit: https://claude.ai/oauth/authorize?code=true&x=1."
        XCTAssertEqual(HarnessManager.httpsURLs(in: line).map(\.absoluteString), ["https://claude.ai/oauth/authorize?code=true&x=1"])
        XCTAssertEqual(HarnessManager.deviceCode(in: "   EZ5Z-2WBRJ"), "EZ5Z-2WBRJ")
        XCTAssertNil(HarnessManager.deviceCode(in: "Use code ABCD-1234 now"))
        let osc = "\u{1B}]8;;https://accounts.google.com/o/oauth2/auth?client_id=1\u{07}Sign in\u{1B}]8;;\u{07}"
        XCTAssertEqual(HarnessManager.osc8URLs(in: osc).first?.host, "accounts.google.com")
    }

    func testCatalogScriptsAreValidBash() throws {
        var scripts: [(String, String)] = []
        for spec in HarnessCatalog.all {
            scripts += [("\(spec.binary).install", spec.installScript), ("\(spec.binary).uninstall", spec.uninstallScript),
                        ("\(spec.binary).version", spec.versionScript)]
            if let ar = spec.archiveInstallScript { scripts.append(("\(spec.binary).archiveInstall", ar)) }
            if let a = spec.authStatusScript { scripts.append(("\(spec.binary).auth", a)) }
            if let l = spec.logoutScript { scripts.append(("\(spec.binary).logout", l)) }
            if let k = spec.apiKey?.applyScript { scripts.append(("\(spec.binary).apikey", k)) }
        }
        scripts.append(("dsh.launch", AgentProviderKind.deepSeekHarness.launchCommand().args[1]))
        for (name, body) in scripts {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-n", "-c", body]
            let err = Pipe()
            p.standardError = err
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "\(name): \(String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")
        }
    }

    func testDshLaunchesWebUIAndOthersExecDirectly() {
        let dsh = AgentProviderKind.deepSeekHarness.launchCommand()
        XCTAssertEqual(dsh.command, "/bin/bash")
        XCTAssertTrue(dsh.args.last!.contains("dsh web --host 127.0.0.1 --port 3080"))
        let agy = AgentProviderKind.antigravity.launchCommand(extraArgs: ["-x"])
        XCTAssertEqual(agy.command, "agy")
        XCTAssertEqual(agy.args, ["-x"])
    }

    func testRefreshInstallAndAPIKeyEnvironment() async throws {
        let bus = ScriptedGuestBus()
        await bus.setExecHandler { p in
            if p.command.contains("command -v claude") { return (0, "2.1.334\n") }
            if p.command.contains("claude auth status") {
                return p.env["ANTHROPIC_API_KEY"] == "sk-ant-test" ? (0, "API key\n") : (1, "Not logged in\n")
            }
            return (1, "")
        }
        let creds = InMemoryHarnessCredentialStore()
        let mgr = HarnessManager(bus: bus, credentials: creds, pollInterval: .milliseconds(10))
        await mgr.refresh([.claudeCode, .codex])
        var claude = await mgr.status(for: .claudeCode)
        XCTAssertEqual(claude.install, .installed(version: "2.1.334"))
        XCTAssertEqual(claude.auth, .loggedOut("Not logged in"))
        let codexStatus = await mgr.status(for: .codex)
        XCTAssertEqual(codexStatus.install, .notInstalled)

        try await mgr.setAPIKey(" sk-ant-test ", for: .claudeCode)
        claude = await mgr.status(for: .claudeCode)
        XCTAssertTrue(claude.hasStoredAPIKey)
        XCTAssertEqual(claude.auth, .loggedIn("API key"))
        let env = await mgr.launchEnvironment(for: .claudeCode)
        XCTAssertEqual(env, ["ANTHROPIC_API_KEY": "sk-ant-test"])
        // codex keys are applied once via its login command, not injected.
        let codexEnv = await mgr.launchEnvironment(for: .codex)
        XCTAssertEqual(codexEnv, [:])

        await mgr.logout(.claudeCode)
        let cleared = await mgr.launchEnvironment(for: .claudeCode)
        XCTAssertEqual(cleared, [:])
        XCTAssertNil(creds.apiKey(for: .claudeCode))
    }

    func testInstallWaitsForProcessExit() async throws {
        let bus = ScriptedGuestBus()
        let installed = LockedFlag()
        await bus.setExecHandler { p in
            if p.command.contains("command -v codex") { return installed.value ? (0, "0.173.0") : (1, "") }
            if p.command.contains("codex login status") { return (1, "Not logged in") }
            return (1, "")
        }
        await bus.setOnSpawn { p in
            installed.value = true
            Task { try await bus.pushNotification(ACPMethod.processExited,
                                                  ProcessExitedPayload(sessionID: p.sessionID, pid: 4242, exitCode: 0)) }
        }
        let mgr = HarnessManager(bus: bus, credentials: InMemoryHarnessCredentialStore())
        await mgr.attach()
        try await mgr.install(.codex)
        let spawns = await bus.spawns
        XCTAssertEqual(spawns.first?.sessionID, "mc-install-codex")
        XCTAssertEqual(spawns.first?.command, "/bin/bash")
        XCTAssertTrue(spawns.first!.args[1].contains("@openai/codex"))
        let s = await mgr.status(for: .codex)
        XCTAssertEqual(s.install, .installed(version: "0.173.0"))
    }

    func testAntigravityAndDshInstallScriptsAvoidKnownPitfalls() {
        let agy = HarnessCatalog.antigravity.installScript
        XCTAssertTrue(agy.contains("export TMPDIR=\"$HOME/.cache/mc-tmp\""))
        XCTAssertTrue(agy.contains("bak=\"$HOME/.local/bin/.agy.bak.$$\""))
        XCTAssertTrue(agy.contains("mv -f \"$bin\" \"$bak\""))
        XCTAssertTrue(agy.contains("chmod 755 \"$bin\""))
        XCTAssertTrue(agy.contains("\"$bin\" --version"))
        XCTAssertTrue(agy.contains("sync "))

        let dsh = HarnessCatalog.deepSeek.installScript
        XCTAssertFalse(dsh.contains("apt-get install"))
        XCTAssertTrue(dsh.contains("export TMPDIR=\"$HOME/.cache/mc-tmp\""))
        XCTAssertTrue(dsh.contains("node-${NODE_VER}-linux-arm64.tar.gz"))
        XCTAssertTrue(dsh.contains("--ignore-scripts"))
        XCTAssertTrue(dsh.contains("NODE_OPTIONS=\"--max-old-space-size=${heap_mb}\""))
        XCTAssertTrue(dsh.contains("sync "))
    }

    func testInstallReportsFailureWhenPostCheckFailsDespiteZeroExitCode() async throws {
        let bus = ScriptedGuestBus()
        await bus.setExecHandler { p in
            if p.command.contains("AGY_CLI_DISABLE_AUTO_UPDATE") {
                return (42, "timeout: failed to run command 'agy': Permission denied\n")
            }
            return (1, "")
        }
        await bus.setOnSpawn { p in
            _ = Task { try? await bus.pushNotification(ACPMethod.processExited,
                                                       ProcessExitedPayload(sessionID: p.sessionID, pid: 4243, exitCode: 0)) }
        }
        let mgr = HarnessManager(bus: bus, credentials: InMemoryHarnessCredentialStore())
        let stream = await mgr.events()
        await mgr.attach()

        let finished = Task<HarnessEvent?, Never> {
            for await e in stream {
                if case .operationFinished(.antigravity, _, _, _) = e { return e }
            }
            return nil
        }
        try await mgr.install(.antigravity)
        let ev = await finished.value
        guard case .operationFinished(.antigravity, let op, let ok, let detail) = ev else {
            return XCTFail("expected operationFinished event")
        }
        XCTAssertEqual(op, "install")
        XCTAssertFalse(ok)
        XCTAssertTrue(detail.contains("Permission denied"))
        let status = await mgr.status(for: .antigravity)
        if case .failed(let msg) = status.install {
            XCTAssertTrue(msg.contains("Permission denied"))
        } else {
            XCTFail("expected .failed install status, got \(status.install)")
        }
    }

    func testInstallFromArchivePassesGuestPathViaEnv() async throws {
        let bus = ScriptedGuestBus()
        let installed = LockedFlag()
        await bus.setExecHandler { p in
            if p.command.contains("command -v dsh") { return installed.value ? (0, "0.2.2-rc.5\n") : (1, "") }
            return (1, "")
        }
        await bus.setOnSpawn { p in
            installed.value = true
            _ = Task { try? await bus.pushNotification(ACPMethod.processExited,
                                                       ProcessExitedPayload(sessionID: p.sessionID, pid: 4244, exitCode: 0)) }
        }
        let mgr = HarnessManager(bus: bus, credentials: InMemoryHarnessCredentialStore())
        await mgr.attach()
        try await mgr.installFromArchive(.deepSeekHarness, guestArchivePath: "/workspace/.mc-imports/dsh.tar.gz")
        let spawn = await bus.spawns.last
        XCTAssertEqual(spawn?.env["MC_ARCHIVE_PATH"], "/workspace/.mc-imports/dsh.tar.gz")
        XCTAssertTrue(spawn?.args[1].contains("tar -xzf \"$MC_ARCHIVE_PATH\"") == true)
        let status = await mgr.status(for: .deepSeekHarness)
        XCTAssertEqual(status.install, .installed(version: "0.2.2-rc.5"))
    }

    func testLoginCollectsURLsAndSucceedsWhenSignedIn() async throws {
        let bus = ScriptedGuestBus()
        let signedIn = LockedFlag()
        await bus.setExecHandler { p in
            if p.command.contains("command -v claude") { return (0, "2.1.334") }
            if p.command.contains("claude auth status") { return signedIn.value ? (0, "Logged in as user") : (1, "Not logged in") }
            return (1, "")
        }
        let mgr = HarnessManager(bus: bus, credentials: InMemoryHarnessCredentialStore(), pollInterval: .milliseconds(20),
                                 postLoginGraceScale: 0.05)
        await mgr.attach()
        await mgr.refresh([.claudeCode])
        try await mgr.startLogin(.claudeCode, method: .claudeSubscription)
        let spawn = await bus.spawns.last
        XCTAssertEqual(spawn?.command, "claude")
        XCTAssertEqual(spawn?.args, ["auth", "login", "--claudeai"])

        await bus.pushPTY("Opening browser to sign in…\r\nIf the browser didn't open, visit:\r\n\u{1B}[1mhttps://claude.ai/oauth/authori")
        await bus.pushPTY("ze?z-abc\u{1B}[0m\r\nPaste code here if prompted > ")
        try await bus.pushNotification(ACPMethod.guestOpenURL,
                                       GuestOpenURLPayload(sessionID: "mc-login-claude-code", url: "https://claude.ai/oauth/authorize?z-abc&full=1"))
        try await waitUntil { await mgr.currentLogin()?.urls.count == 2 }
        let urls = await mgr.currentLogin()!.urls.map(\.absoluteString)
        XCTAssertEqual(Set(urls), ["https://claude.ai/oauth/authorize?z-abc", "https://claude.ai/oauth/authorize?z-abc&full=1"])

        try await mgr.submitLoginInput("CODE#123")
        let typed = await bus.ptyInput
        XCTAssertEqual(typed, ["CODE#123\r"])

        signedIn.value = true
        try await waitUntil { await mgr.currentLogin()?.phase == .succeeded("Logged in as user") }
        // The login CLI is stopped only after a grace period (scaled to 4 s × 0.05 here).
        let early = await bus.kills
        XCTAssertEqual(early, [])
        try await waitUntil { await bus.kills == ["mc-login-claude-code"] }
    }

    func testOpenURLOutsideLoginIsForwardedToUI() async throws {
        let bus = ScriptedGuestBus()
        let mgr = HarnessManager(bus: bus, credentials: InMemoryHarnessCredentialStore())
        let events = await mgr.events()
        await mgr.attach()
        try await bus.pushNotification(ACPMethod.guestOpenURL, GuestOpenURLPayload(sessionID: "sess-1", url: "https://example.com/a"))
        for await e in events {
            if case .openURLRequest(let url, let sid) = e {
                XCTAssertEqual(url.absoluteString, "https://example.com/a")
                XCTAssertEqual(sid, "sess-1")
                break
            }
        }
    }

    private func waitUntil(_ cond: @escaping () async -> Bool, timeout: TimeInterval = 3) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if await cond() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition not met")
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

final class OverlayBaseFingerprintTests: XCTestCase {
    func testFingerprintChangesWithContentAndFollowsSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.qcow2"), b = dir.appendingPathComponent("b.qcow2")
        try Data(repeating: 1, count: 20 << 20).write(to: a)
        var other = Data(repeating: 1, count: 20 << 20); other[(20 << 20) - 1] = 2
        try other.write(to: b)
        let link = dir.appendingPathComponent("base.qcow2")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        let fa = QEMUVMManager.baseImageFingerprint(a)
        XCTAssertNotNil(fa)
        XCTAssertEqual(QEMUVMManager.baseImageFingerprint(link), fa)
        XCTAssertNotEqual(QEMUVMManager.baseImageFingerprint(b), fa)
    }
}

final class GuestGitBackendTests: XCTestCase {
    func testCommandsRunInGuestWithMappedPaths() async throws {
        let bus = ScriptedGuestBus()
        await bus.setExecHandler { _ in (0, "") }
        let root = URL(fileURLWithPath: "/var/mobile/Documents/Workspaces")
        let git = GuestGitBackend(bus: bus, workspacesRootURL: root)
        try await git.initRepository(path: root.appendingPathComponent("demo").path)
        try await git.addWorktree(repoPath: root.appendingPathComponent("demo").path, worktreeName: "demo-s1",
                                  worktreePath: root.appendingPathComponent(".worktrees/demo-s1").path, branchName: "mobilecode/s1")
        let execs = await bus.execs
        XCTAssertEqual(execs[0].env["MC_REPO"], "/workspace/demo")
        XCTAssertTrue(execs[0].command.contains("git init -q -b main"))
        XCTAssertEqual(execs[1].env["MC_WT"], "/workspace/.worktrees/demo-s1")
        XCTAssertEqual(execs[1].env["MC_BRANCH"], "mobilecode/s1")
        do {
            try await git.initRepository(path: "/etc/evil")
            XCTFail("paths outside Workspaces must be rejected")
        } catch GitWorktreeError.repositoryOutsideWorkspaceRoot {}
    }

    func testFailureSurfacesStderr() async throws {
        let bus = ScriptedGuestBus()
        await bus.setExecHandler { _ in (128, "") }
        let git = GuestGitBackend(bus: bus, workspacesRootURL: URL(fileURLWithPath: "/ws"))
        do {
            try await git.initRepository(path: "/ws/a")
            XCTFail("expected failure")
        } catch GitWorktreeError.gitOperationFailed(let m) {
            XCTAssertEqual(m, "exit 128")
        }
    }

    func testCreateRepositoryWithSystemGit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mgr = GitWorktreeManager(workspacesRootURL: root, backend: MacOSSystemGitBackend())
        let repo = try await mgr.createRepository(named: "新项目-1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git").path))
        let wt = try await mgr.createWorktree(forRepository: repo, taskID: "sess-1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wt.worktreeHostPath))
        do { _ = try await mgr.createRepository(named: "../escape"); XCTFail("bad name accepted") } catch {}
    }
}

final class ModelArgsTests: XCTestCase {
    func testModelAndEffortFlagsPerCLI() {
        XCTAssertEqual(AgentProviderKind.claudeCode.modelArgs(model: "opus", effort: "high"),
                       ["--model", "opus", "--effort", "high"])
        XCTAssertEqual(AgentProviderKind.codex.modelArgs(model: "gpt-5.5", effort: "minimal"),
                       ["-m", "gpt-5.5", "-c", "model_reasoning_effort=\"minimal\""])
        XCTAssertEqual(AgentProviderKind.antigravity.modelArgs(model: "Gemini 4 Neon", effort: "xhigh"),
                       ["--model", "Gemini 4 Neon", "--effort", "xhigh"])
        XCTAssertEqual(AgentProviderKind.openCode.modelArgs(model: "anthropic/claude-opus-5-5", effort: "high"),
                       ["--model", "anthropic/claude-opus-5-5"])
        // Unsupported effort values and empty strings are dropped.
        XCTAssertEqual(AgentProviderKind.codex.modelArgs(model: "", effort: "max"), [])
        XCTAssertEqual(AgentProviderKind.claudeCode.modelArgs(model: nil, effort: nil), [])
        XCTAssertEqual(AgentProviderKind.deepSeekHarness.modelArgs(model: "x", effort: "high"), [])
    }
}
