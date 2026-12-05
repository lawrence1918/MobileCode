import XCTest
@testable import MobileCodeCore

private actor RelayTestBus: GuestBusProtocol {
    var execs: [ExecRunParams] = []
    var spawns: [ProcessSpawnParams] = []
    var execHandler: @Sendable (ExecRunParams) -> (Int, String, String) = { _ in (0, "", "") }

    func setExecHandler(_ h: @escaping @Sendable (ExecRunParams) -> (Int, String, String)) {
        execHandler = h
    }

    func ptyOutputStream() async -> AsyncStream<Data> { AsyncStream { _ in } }
    func notificationStream() async -> AsyncStream<RPCMessage> { AsyncStream { _ in } }
    func writePTYInput(_ data: Data) async throws {}
    func setInboundRequestHandler(_ handler: @escaping @Sendable (RPCMessage) async -> RPCMessage) async {}

    func call<Params: Encodable, Result: Decodable>(method: String, params: Params?, timeoutSeconds: TimeInterval) async throws -> Result {
        let json = try params.map { try JSONValue.from($0) }
        switch method {
        case ACPMethod.execRun:
            let p = try json!.decode(ExecRunParams.self)
            execs.append(p)
            let (code, out, err) = execHandler(p)
            return try JSONValue.from(ExecRunResult(
                execID: p.execID, exitCode: code, stdout: out, stderr: err, durationMs: 1, timedOut: false
            )).decode(Result.self)
        case ACPMethod.processSpawn:
            let p = try json!.decode(ProcessSpawnParams.self)
            spawns.append(p)
            return try JSONValue.from(ProcessSpawnResult(sessionID: p.sessionID, pid: 5555, state: "running")).decode(Result.self)
        default:
            return try JSONValue.from(["ok": true]).decode(Result.self)
        }
    }
}

private struct StubProber: HarnessRelayProbing {
    let result: RelayProbeResult
    func probe(for kind: AgentProviderKind, baseURL: String, apiKey: String) async -> RelayProbeResult {
        result
    }
}

final class HarnessRelayTests: XCTestCase {

    // MARK: - Resolver & Auto-Inference

    func testClaudeURLNormalizationAndAuthHeader() throws {
        // Generic relay with trailing /v1 -> strips /v1, uses ANTHROPIC_AUTH_TOKEN
        let generic = try HarnessRelayResolver.resolve(
            for: .claudeCode,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com/v1/"),
            apiKey: "sk-relay-123"
        )
        XCTAssertEqual(generic.effectiveProtocol, .anthropic)
        XCTAssertEqual(generic.effectiveURL, "https://relay.example.com")
        XCTAssertEqual(generic.claudeAuthEnvVar, "ANTHROPIC_AUTH_TOKEN")

        // Known vendor bare origin -> auto-appends /anthropic
        let deepseek = try HarnessRelayResolver.resolve(
            for: .claudeCode,
            config: HarnessRelayConfig(baseURL: "api.deepseek.com"),
            apiKey: "sk-ds"
        )
        XCTAssertEqual(deepseek.effectiveURL, "https://api.deepseek.com/anthropic")

        // Official Anthropic host -> auto picks ANTHROPIC_API_KEY
        let official = try HarnessRelayResolver.resolve(
            for: .claudeCode,
            config: HarnessRelayConfig(baseURL: "https://api.anthropic.com/v1/messages"),
            apiKey: "sk-ant-123"
        )
        XCTAssertEqual(official.effectiveURL, "https://api.anthropic.com")
        XCTAssertEqual(official.claudeAuthEnvVar, "ANTHROPIC_API_KEY")

        // preserveExactURL keeps trailing /v1 verbatim
        let exact = try HarnessRelayResolver.resolve(
            for: .claudeCode,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com/custom/v1", preserveExactURL: true, claudeAuthHeader: .apiKey),
            apiKey: "sk-x"
        )
        XCTAssertEqual(exact.effectiveURL, "https://relay.example.com/custom/v1")
        XCTAssertEqual(exact.claudeAuthEnvVar, "ANTHROPIC_API_KEY")
    }

    func testCodexNormalizationAndWebSearchBlacklist() throws {
        let generic = try HarnessRelayResolver.resolve(
            for: .codex,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com"),
            apiKey: "sk-1"
        )
        XCTAssertEqual(generic.effectiveProtocol, .openaiResponses)
        XCTAssertEqual(generic.effectiveURL, "https://relay.example.com/v1")
        XCTAssertEqual(generic.codexWireAPI, "responses")
        XCTAssertFalse(generic.codexDisableWebSearch)

        // DNS label boundary: api.xyz.ai must NOT match z.ai
        let nonColliding = try HarnessRelayResolver.resolve(
            for: .codex,
            config: HarnessRelayConfig(baseURL: "https://api.xyz.ai/v1"),
            apiKey: "sk-1"
        )
        XCTAssertFalse(nonColliding.codexDisableWebSearch)

        // z.ai and open.bigmodel.cn auto-disable web_search
        let zai = try HarnessRelayResolver.resolve(
            for: .codex,
            config: HarnessRelayConfig(baseURL: "https://api.z.ai/api/coding/paas/v4"),
            apiKey: "sk-1"
        )
        XCTAssertEqual(zai.effectiveURL, "https://api.z.ai/api/coding/paas/v4")
        XCTAssertTrue(zai.codexDisableWebSearch)

        // Aggregator fronting a GLM model disables web_search by model prefix
        let agg = try HarnessRelayResolver.resolve(
            for: .codex,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com", defaultModel: "z-ai/glm-5.3"),
            apiKey: "sk-1"
        )
        XCTAssertTrue(agg.codexDisableWebSearch)

        // User can override wire_api to chat and keep web_search default in Advanced Options
        let override = try HarnessRelayResolver.resolve(
            for: .codex,
            config: HarnessRelayConfig(baseURL: "https://api.z.ai/v1", protocolOverride: .openaiChat, codexWebSearch: .default),
            apiKey: "sk-1"
        )
        XCTAssertEqual(override.codexWireAPI, "chat")
        XCTAssertFalse(override.codexDisableWebSearch)
    }

    func testAntigravityProtocolInferenceAndURLStripping() throws {
        // Google Gemini URL or AIza key -> genai, strips /v1beta
        let gemini = try HarnessRelayResolver.resolve(
            for: .antigravity,
            config: HarnessRelayConfig(baseURL: "https://generativelanguage.googleapis.com/v1beta/"),
            apiKey: "AIzaSyTest"
        )
        XCTAssertEqual(gemini.effectiveProtocol, .geminiNative)
        XCTAssertEqual(gemini.agyWireProtocol, "genai")
        XCTAssertEqual(gemini.effectiveURL, "https://generativelanguage.googleapis.com")

        // OpenAI-style relay with /v1 and sk- key -> openai, strips /v1
        let openai = try HarnessRelayResolver.resolve(
            for: .antigravity,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com/v1"),
            apiKey: "sk-123"
        )
        XCTAssertEqual(openai.effectiveProtocol, .openaiChat)
        XCTAssertEqual(openai.agyWireProtocol, "openai")
        XCTAssertEqual(openai.effectiveURL, "https://relay.example.com")
    }

    func testOpenCodeAndDshAutoInferenceAndFallbackModels() throws {
        let ocAnthropic = try HarnessRelayResolver.resolve(
            for: .openCode,
            config: HarnessRelayConfig(baseURL: "https://api.kimi.com/anthropic"),
            apiKey: "sk-ant-1"
        )
        XCTAssertEqual(ocAnthropic.effectiveProtocol, .anthropic)
        XCTAssertEqual(ocAnthropic.openCodeNPM, "@ai-sdk/anthropic")
        XCTAssertEqual(ocAnthropic.effectiveURL, "https://api.kimi.com/anthropic/v1")
        XCTAssertFalse(ocAnthropic.models.isEmpty)

        let dshDefault = try HarnessRelayResolver.resolve(
            for: .deepSeekHarness,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com"),
            apiKey: "sk-1"
        )
        XCTAssertEqual(dshDefault.effectiveProtocol, .openaiChat)
        XCTAssertEqual(dshDefault.dshAPI, "openai-completions")
        XCTAssertEqual(dshDefault.effectiveURL, "https://relay.example.com/v1")
        XCTAssertFalse(dshDefault.models.isEmpty)
    }

    func testRelayProberParsesOpenAIAndGeminiResponses() async {
        let openAIData = Data(#"{"data":[{"id":"gpt-5"},{"id":"claude-sonnet-4-5"}]}"#.utf8)
        let prober = URLSessionRelayProber { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (openAIData, resp)
        }
        let r = await prober.probe(for: .antigravity, baseURL: "https://relay.example.com", apiKey: "sk-test")
        XCTAssertEqual(r.detectedProtocol, .openaiChat)
        XCTAssertEqual(r.models, ["gpt-5", "claude-sonnet-4-5"])

        let geminiData = Data(#"{"models":[{"name":"models/gemini-2.5-pro"},{"name":"models/gemini-2.5-flash"}]}"#.utf8)
        let gemProber = URLSessionRelayProber { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (geminiData, resp)
        }
        let gr = await gemProber.probe(for: .antigravity, baseURL: "https://generativelanguage.googleapis.com", apiKey: "AIza-test")
        XCTAssertEqual(gr.detectedProtocol, .geminiNative)
        XCTAssertEqual(gr.models, ["gemini-2.5-pro", "gemini-2.5-flash"])
    }

    // MARK: - End-to-End Node.js Config Patcher Tests (real files in temp $HOME)

    private func runNodePatcher(_ payload: HarnessRelayConfigWriter.Payload, home: URL) throws -> (exitCode: Int32, stderr: String) {
        let nodePath = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        let exe = try XCTUnwrap(nodePath, "node binary required to test config patcher")
        let encoded = try HarnessRelayConfigWriter.encodePayload(payload)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["-e", HarnessRelayConfigWriter.nodeScript]
        p.environment = [
            "HOME": home.path,
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "MC_RELAY_PAYLOAD": encoded,
        ]
        let errPipe = Pipe()
        p.standardError = errPipe
        try p.run()
        p.waitUntilExit()
        let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (p.terminationStatus, stderr)
    }

    func testNodePatcherClaudePreservesUserSettingsAndCleansOnDisable() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("mc-relay-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let settingsURL = home.appendingPathComponent(".claude/settings.json")
        try #"{"permissions":{"allow":["Read"]},"env":{"USER_CUSTOM_VAR":"keep-me"}}"#.write(to: settingsURL, atomically: true, encoding: .utf8)

        let spec = try HarnessRelayResolver.resolve(
            for: .claudeCode,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com/v1", defaultModel: "kimi-k3", claudeDisableExperimentalBetas: true),
            apiKey: "sk-secret"
        )
        let apply = try runNodePatcher(HarnessRelayConfigWriter.makeApplyPayload(spec: spec, apiKey: "sk-secret"), home: home)
        XCTAssertEqual(apply.exitCode, 0, apply.stderr)

        let afterApply = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as! [String: Any]
        XCTAssertNotNil(afterApply["permissions"])
        let env = afterApply["env"] as! [String: String]
        XCTAssertEqual(env["USER_CUSTOM_VAR"], "keep-me")
        XCTAssertEqual(env["ANTHROPIC_BASE_URL"], "https://relay.example.com")
        XCTAssertEqual(env["ANTHROPIC_AUTH_TOKEN"], "sk-secret")
        XCTAssertEqual(env["ANTHROPIC_MODEL"], "kimi-k3")
        XCTAssertEqual(env["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"], "1")

        let claudeJson = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent(".claude.json"))) as! [String: Any]
        XCTAssertEqual(claudeJson["hasCompletedOnboarding"] as? Bool, true)

        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeCheckPayload(for: .claudeCode), home: home).exitCode, 0)

        let disable = try runNodePatcher(HarnessRelayConfigWriter.makeDisablePayload(for: .claudeCode, clearClaudeBetas: true), home: home)
        XCTAssertEqual(disable.exitCode, 0, disable.stderr)

        let afterDisable = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as! [String: Any]
        XCTAssertNotNil(afterDisable["permissions"])
        let envAfter = afterDisable["env"] as! [String: String]
        XCTAssertEqual(envAfter["USER_CUSTOM_VAR"], "keep-me")
        XCTAssertNil(envAfter["ANTHROPIC_BASE_URL"])
        XCTAssertNil(envAfter["ANTHROPIC_AUTH_TOKEN"])
        XCTAssertNil(envAfter["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"])
        XCTAssertNotEqual(try runNodePatcher(HarnessRelayConfigWriter.makeCheckPayload(for: .claudeCode), home: home).exitCode, 0)
    }

    func testNodePatcherCodexPreservesTablesAndComments() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("mc-relay-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let configURL = home.appendingPathComponent(".codex/config.toml")
        let initial = """
        # User comment
        approval_policy = "on-request"

        [mcp_servers.fs]
        command = "npx"
        """
        try initial.write(to: configURL, atomically: true, encoding: .utf8)

        let spec = try HarnessRelayResolver.resolve(
            for: .codex,
            config: HarnessRelayConfig(baseURL: "https://api.z.ai/api/coding/paas/v4", defaultModel: "glm-5"),
            apiKey: "sk-codex-1"
        )
        let apply = try runNodePatcher(HarnessRelayConfigWriter.makeApplyPayload(spec: spec, apiKey: "sk-codex-1"), home: home)
        XCTAssertEqual(apply.exitCode, 0, apply.stderr)

        let text = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertTrue(text.contains(#"model_provider = "custom""#))
        XCTAssertTrue(text.contains(#"web_search = "disabled""#))
        XCTAssertTrue(text.contains("[model_providers.custom]"))
        XCTAssertTrue(text.contains(#"base_url = "https://api.z.ai/api/coding/paas/v4""#))
        XCTAssertTrue(text.contains(#"experimental_bearer_token = "sk-codex-1""#))
        XCTAssertTrue(text.contains("requires_openai_auth = false"))
        XCTAssertTrue(text.contains("# User comment"))
        XCTAssertTrue(text.contains(#"approval_policy = "on-request""#))
        XCTAssertTrue(text.contains("[mcp_servers.fs]"))

        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeCheckPayload(for: .codex), home: home).exitCode, 0)

        let disable = try runNodePatcher(HarnessRelayConfigWriter.makeDisablePayload(for: .codex), home: home)
        XCTAssertEqual(disable.exitCode, 0, disable.stderr)

        let restored = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(restored.contains("[model_providers.custom]"))
        XCTAssertFalse(restored.contains("experimental_bearer_token"))
        XCTAssertFalse(restored.contains(#"model_provider = "custom""#))
        XCTAssertTrue(restored.contains(#"approval_policy = "on-request""#))
        XCTAssertTrue(restored.contains("[mcp_servers.fs]"))
    }

    func testNodePatcherAntigravityOpenCodeAndDshRoundTrip() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("mc-relay-all-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        // 1. Antigravity (~/.gemini/config/config.json)
        let agyConfig = home.appendingPathComponent(".gemini/config/config.json")
        try FileManager.default.createDirectory(at: agyConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"userSettings":{"theme":"dark"}}"#.write(to: agyConfig, atomically: true, encoding: .utf8)

        let agySpec = try HarnessRelayResolver.resolve(
            for: .antigravity,
            config: HarnessRelayConfig(baseURL: "https://generativelanguage.googleapis.com/v1beta"),
            apiKey: "AIza-key"
        )
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeApplyPayload(spec: agySpec, apiKey: "AIza-key"), home: home).exitCode, 0)
        let agyDoc = try JSONSerialization.jsonObject(with: Data(contentsOf: agyConfig)) as! [String: Any]
        XCTAssertNotNil(agyDoc["userSettings"])
        let gw = agyDoc["gateway"] as! [String: Any]
        XCTAssertEqual(gw["enabled"] as? Bool, true)
        XCTAssertEqual(gw["url"] as? String, "https://generativelanguage.googleapis.com")
        XCTAssertEqual(gw["wireProtocol"] as? String, "genai")
        XCTAssertEqual((gw["customHeaders"] as? [String: String])?["x-goog-api-key"], "AIza-key")
        XCTAssertNil(agyDoc["models"])
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeCheckPayload(for: .antigravity), home: home).exitCode, 0)
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeDisablePayload(for: .antigravity), home: home).exitCode, 0)
        let agyAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: agyConfig)) as! [String: Any]
        XCTAssertNil(agyAfter["gateway"])
        XCTAssertNotNil(agyAfter["userSettings"])

        // 2. OpenCode (~/.config/opencode/opencode.json)
        let ocConfig = home.appendingPathComponent(".config/opencode/opencode.json")
        try FileManager.default.createDirectory(at: ocConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"theme":"gruvbox","provider":{"existing":{"name":"Keep"}}}"#.write(to: ocConfig, atomically: true, encoding: .utf8)
        let ocSpec = try HarnessRelayResolver.resolve(
            for: .openCode,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com"),
            apiKey: "sk-oc",
            probe: RelayProbeResult(models: ["gpt-5", "claude-sonnet-4-5"])
        )
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeApplyPayload(spec: ocSpec, apiKey: "sk-oc"), home: home).exitCode, 0)
        let ocDoc = try JSONSerialization.jsonObject(with: Data(contentsOf: ocConfig)) as! [String: Any]
        XCTAssertEqual(ocDoc["theme"] as? String, "gruvbox")
        XCTAssertEqual(ocDoc["model"] as? String, "mobilecode-relay/gpt-5")
        let providers = ocDoc["provider"] as! [String: Any]
        XCTAssertNotNil(providers["existing"])
        XCTAssertNotNil(providers["mobilecode-relay"])
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeCheckPayload(for: .openCode), home: home).exitCode, 0)
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeDisablePayload(for: .openCode), home: home).exitCode, 0)
        let ocAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: ocConfig)) as! [String: Any]
        XCTAssertNil((ocAfter["provider"] as? [String: Any])?["mobilecode-relay"])
        XCTAssertNotNil((ocAfter["provider"] as? [String: Any])?["existing"])
        XCTAssertNil(ocAfter["model"])

        // 3. DeepSeek Harness (~/.dsh/.credentials.yaml + profiles/{acp,web}/cordis.patch.yml)
        let dshAcp = home.appendingPathComponent(".dsh/profiles/acp/cordis.patch.yml")
        try FileManager.default.createDirectory(at: dshAcp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "- id: mcp\n  config:\n    keep: true\n".write(to: dshAcp, atomically: true, encoding: .utf8)
        let dshSpec = try HarnessRelayResolver.resolve(
            for: .deepSeekHarness,
            config: HarnessRelayConfig(baseURL: "https://relay.example.com", defaultModel: "deepseek-chat"),
            apiKey: "sk-dsh"
        )
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeApplyPayload(spec: dshSpec, apiKey: "sk-dsh"), home: home).exitCode, 0)
        let dshText = try String(contentsOf: dshAcp, encoding: .utf8)
        XCTAssertTrue(dshText.contains("- id: mcp"))
        XCTAssertTrue(dshText.contains("mobilecode-relay:"))
        XCTAssertTrue(dshText.contains(#"apiKeyEnv: "MOBILECODE_DSH_RELAY""#))
        let credText = try String(contentsOf: home.appendingPathComponent(".dsh/.credentials.yaml"), encoding: .utf8)
        XCTAssertTrue(credText.contains(#"MOBILECODE_DSH_RELAY: "sk-dsh""#))
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeCheckPayload(for: .deepSeekHarness), home: home).exitCode, 0)
        XCTAssertEqual(try runNodePatcher(HarnessRelayConfigWriter.makeDisablePayload(for: .deepSeekHarness), home: home).exitCode, 0)
        let dshAfter = try String(contentsOf: dshAcp, encoding: .utf8)
        XCTAssertTrue(dshAfter.contains("- id: mcp"))
        XCTAssertFalse(dshAfter.contains("mobilecode-relay:"))
    }

    // MARK: - HarnessManager & ACPSessionManager Integration

    func testHarnessManagerApplyDisableAndACPLaunch() async throws {
        let bus = RelayTestBus()
        await bus.setExecHandler { p in
            if p.command.contains("command -v agy") { return (0, "1.5.20\n", "") }
            if p.command.contains("find \"$HOME/.gemini\"") { return (1, "未登录\n", "") }
            if p.command == HarnessRelayConfigWriter.execCommand { return (0, "", "") }
            return (0, "", "")
        }
        let creds = InMemoryHarnessCredentialStore()
        let relayStore = InMemoryHarnessRelayStore()
        let mgr = HarnessManager(
            bus: bus,
            credentials: creds,
            relays: relayStore,
            prober: StubProber(result: RelayProbeResult(detectedProtocol: .openaiChat, models: ["gpt-5"]))
        )

        let resolved = try await mgr.applyRelay(
            HarnessRelayConfig(baseURL: "https://relay.example.com"),
            apiKey: "sk-agy-relay",
            for: .antigravity
        )
        XCTAssertEqual(resolved.effectiveProtocol, .openaiChat)
        XCTAssertEqual(creds.relayAPIKey(for: .antigravity), "sk-agy-relay")

        let st = await mgr.status(for: .antigravity)
        XCTAssertTrue(st.isRelayActive)
        XCTAssertTrue(st.auth.isLoggedIn)

        // Launch env passes internal marker so ACPSessionManager skips forced Google OAuth!
        let env = await mgr.launchEnvironment(for: .antigravity)
        XCTAssertEqual(env[ACPSessionManager.relayActiveEnvKey], "1")
        let dummySession = AgentSession(
            title: "t",
            repositoryPath: "/tmp/r",
            worktreePath: "/tmp/r",
            guestWorktreePath: "/workspace/r",
            gitBranch: "main",
            activeProvider: .antigravity
        )
        let acpCfg = ACPSessionManager.makeLaunchConfig(for: dummySession, env: env)
        XCTAssertFalse(acpCfg.authenticateEagerly)
        XCTAssertNil(acpCfg.authMethodID)
        XCTAssertNil(acpCfg.env[ACPSessionManager.relayActiveEnvKey])

        // Disable relay preserves saved URL/key for convenient re-enable, clears active flag.
        try await mgr.disableRelay(for: .antigravity, clearSavedConfig: false)
        let stAfter = await mgr.status(for: .antigravity)
        XCTAssertFalse(stAfter.isRelayActive)
        XCTAssertEqual(stAfter.relay?.baseURL, "https://relay.example.com")
        XCTAssertTrue(stAfter.hasStoredRelayKey)

        // Official launch restores eager oauth-personal for agy.
        let officialEnv = await mgr.launchEnvironment(for: .antigravity)
        let officialCfg = ACPSessionManager.makeLaunchConfig(for: dummySession, env: officialEnv)
        XCTAssertTrue(officialCfg.authenticateEagerly)
        XCTAssertEqual(officialCfg.authMethodID, "oauth-personal")
    }

    func testRelayKeepsAllDiscoveredModelsWithoutCapAndSupportsRefresh() async throws {
        let all120 = (1...120).map { "model-\($0)" }
        let bus = RelayTestBus()
        let creds = InMemoryHarnessCredentialStore()
        let relayStore = InMemoryHarnessRelayStore()
        let mgr = HarnessManager(
            bus: bus,
            credentials: creds,
            relays: relayStore,
            prober: StubProber(result: RelayProbeResult(models: all120))
        )

        let resolved = try await mgr.applyRelay(
            HarnessRelayConfig(baseURL: "https://cc2.caaa.tech", protocolOverride: .openaiResponses),
            apiKey: "sk-120",
            for: .codex
        )
        XCTAssertEqual(resolved.models.count, 120)
        let st = await mgr.status(for: .codex)
        XCTAssertEqual(st.relay?.discoveredModels.count, 120)
        XCTAssertEqual(st.relay?.discoveredModels.last, "model-120")

        let refreshed = try await mgr.refreshRelayModels(for: .codex)
        XCTAssertEqual(refreshed.count, 120)
    }

    func testCodexACPBridgeTranslatesModelFlagsAndLiveSwitchesWithoutCrash() async throws {
        let nodePath = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        let exe = try XCTUnwrap(nodePath)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mc-codex-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let bridgeFile = tmp.appendingPathComponent("bridge.mjs")
        try ACPGuestBridge.bridgeScriptSource.write(to: bridgeFile, atomically: true, encoding: .utf8)

        // Mock `codex` that strictly mimics codex 0.174+: fails with exit 2 if `-m` appears after `app-server`.
        let mockCodex = tmp.appendingPathComponent("codex")
        let argvLog = tmp.appendingPathComponent("argv.json")
        let turnLog = tmp.appendingPathComponent("turn.json")
        try """
        #!/usr/bin/env node
        const fs = require('node:fs');
        const readline = require('node:readline');
        const argv = process.argv.slice(2);
        fs.writeFileSync(\(String(reflecting: argvLog.path)), JSON.stringify(argv));
        const appIdx = argv.indexOf('app-server');
        if (appIdx === -1 || argv.slice(appIdx + 1).includes('-m')) {
          process.stderr.write("error: unexpected argument '-m' found\\n");
          process.exit(2);
        }
        const rl = readline.createInterface({ input: process.stdin });
        rl.on('line', (line) => {
          const msg = JSON.parse(line);
          if (msg.method === 'initialize') {
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { userAgent: 'codex-mock/0.174.0' } }) + '\\n');
          } else if (msg.method === 'thread/start') {
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { thread: { id: 'thr-1' } } }) + '\\n');
          } else if (msg.method === 'model/list') {
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { data: [{ id: 'gpt-5' }, { id: 'o3-pro' }] } }) + '\\n');
          } else if (msg.method === 'turn/start') {
            fs.writeFileSync(\(String(reflecting: turnLog.path)), JSON.stringify(msg.params));
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { turn: { id: 'turn-1' } } }) + '\\n');
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'item/agentMessage/delta', params: { delta: 'ok:' + msg.params.model + ':' + msg.params.effort } }) + '\\n');
            process.stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'turn/completed', params: { turn: { status: 'completed' } } }) + '\\n');
          }
        });
        """.write(to: mockCodex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

        let port = UInt16.random(in: 49201...49800)
        let token = "tok-\(UUID().uuidString.prefix(8))"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = [bridgeFile.path]
        var env = ProcessInfo.processInfo.environment
        env["MOBILECODE_ACP_PORT"] = String(port)
        env["MOBILECODE_ACP_TOKEN"] = token
        proc.environment = env
        try proc.run()
        defer { proc.terminate() }

        var transport: POSIXTCPACPTransport?
        for _ in 0..<30 {
            if let t = try? POSIXTCPACPTransport(host: "127.0.0.1", port: port, connectTimeoutSeconds: 0.5) {
                transport = t
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let connected = try XCTUnwrap(transport)

        let cfg = ACPLaunchConfig(
            sessionID: "codex-live-1",
            provider: .codex,
            mode: "codex-auto",
            command: mockCodex.path,
            args: ["-m", "gpt-5", "-c", "model_reasoning_effort=\"medium\""],
            cwd: tmp.path,
            env: ["PATH": "\(tmp.path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"],
            bridgeToken: token
        )
        let client = ACPSessionClient(transport: connected, config: cfg)
        let setup = try await client.start()
        XCTAssertEqual(setup.sessionID, "thr-1")

        // Verify mock codex received `-c model="gpt-5"` BEFORE `app-server` and never `-m`.
        let recordedArgv = try JSONDecoder().decode([String].self, from: Data(contentsOf: argvLog))
        XCTAssertEqual(recordedArgv.last, "app-server")
        XCTAssertFalse(recordedArgv.contains("-m"))
        XCTAssertTrue(recordedArgv.contains(#"model="gpt-5""#))

        // Live-switch model & effort via ACP without restarting codex!
        let switchedModel = try await client.setModel("claude-sonnet-4-5")
        let switchedEffort = try await client.setReasoningEffort("high")
        XCTAssertTrue(switchedModel)
        XCTAssertTrue(switchedEffort)

        let turn = try await client.sendPrompt("hello")
        XCTAssertEqual(turn.assistantText, "ok:claude-sonnet-4-5:high")
        await client.close()
    }
}
