import Foundation

/// Wire protocol spoken directly by a guest CLI to a relay endpoint (config-file-only, no local proxy).
public enum HarnessRelayProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case anthropic = "anthropic"
    case openaiResponses = "openai-responses"
    case openaiChat = "openai-chat"
    case geminiNative = "gemini-native"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "自动识别"
        case .anthropic: return "Anthropic Messages"
        case .openaiResponses: return "OpenAI Responses"
        case .openaiChat: return "OpenAI Chat Completions"
        case .geminiNative: return "Gemini Native (genai)"
        }
    }

    public var englishLabel: String {
        switch self {
        case .auto: return "Auto"
        case .anthropic: return "Anthropic Messages"
        case .openaiResponses: return "OpenAI Responses"
        case .openaiChat: return "OpenAI Chat Completions"
        case .geminiNative: return "Gemini Native (genai)"
        }
    }

    public var shortTag: String {
        switch self {
        case .auto: return "auto"
        case .anthropic: return "anthropic"
        case .openaiResponses: return "responses"
        case .openaiChat: return "openai-chat"
        case .geminiNative: return "genai"
        }
    }

    /// Protocols natively supported by `kind` purely via its own config file (without any local proxy).
    public static func supportedProtocols(for kind: AgentProviderKind) -> [HarnessRelayProtocol] {
        switch kind {
        case .claudeCode:
            return [.auto, .anthropic]
        case .codex:
            return [.auto, .openaiResponses, .openaiChat]
        case .antigravity:
            return [.auto, .geminiNative, .openaiChat]
        case .deepSeekHarness:
            return [.auto, .openaiChat, .openaiResponses, .anthropic]
        case .openCode:
            return [.auto, .openaiChat, .openaiResponses, .anthropic, .geminiNative]
        case .nativeAPI, .interactiveShell:
            return []
        }
    }

    /// Whether `kind` supports config-file-only relay switching.
    public static func supportsRelay(for kind: AgentProviderKind) -> Bool {
        !supportedProtocols(for: kind).isEmpty
    }
}

/// How Claude Code sends the relay API key in `~/.claude/settings.json`.
public enum ClaudeRelayAuthHeader: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case authToken = "ANTHROPIC_AUTH_TOKEN"
    case apiKey = "ANTHROPIC_API_KEY"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "自动（中转站用 Bearer，官方用 x-api-key）"
        case .authToken: return "ANTHROPIC_AUTH_TOKEN (Bearer)"
        case .apiKey: return "ANTHROPIC_API_KEY (x-api-key)"
        }
    }

    public var englishLabel: String {
        switch self {
        case .auto: return "Auto (Bearer for relays, x-api-key for Anthropic)"
        case .authToken: return "ANTHROPIC_AUTH_TOKEN (Bearer)"
        case .apiKey: return "ANTHROPIC_API_KEY (x-api-key)"
        }
    }
}

/// Codex `web_search` top-level setting (mirrors cc-switch's blacklist for gateways rejecting hosted `web_search`).
public enum CodexWebSearchMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case disabled = "disabled"
    case `default` = "default"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "自动（已知不兼容网关自动禁用）"
        case .disabled: return "禁用 web_search"
        case .default: return "保持 Codex 默认"
        }
    }

    public var englishLabel: String {
        switch self {
        case .auto: return "Auto (disable on known incompatible gateways)"
        case .disabled: return "Disable web_search"
        case .default: return "Codex Default"
        }
    }
}

/// User-configured relay settings for one harness (non-secret; API key lives in Keychain).
public struct HarnessRelayConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var baseURL: String
    public var protocolOverride: HarnessRelayProtocol
    public var defaultModel: String
    public var preserveExactURL: Bool
    public var claudeAuthHeader: ClaudeRelayAuthHeader
    public var claudeDisableExperimentalBetas: Bool
    public var codexWebSearch: CodexWebSearchMode
    public var resolvedProtocol: HarnessRelayProtocol?
    public var discoveredModels: [String]

    public init(
        enabled: Bool = false,
        baseURL: String = "",
        protocolOverride: HarnessRelayProtocol = .auto,
        defaultModel: String = "",
        preserveExactURL: Bool = false,
        claudeAuthHeader: ClaudeRelayAuthHeader = .auto,
        claudeDisableExperimentalBetas: Bool = false,
        codexWebSearch: CodexWebSearchMode = .auto,
        resolvedProtocol: HarnessRelayProtocol? = nil,
        discoveredModels: [String] = []
    ) {
        self.enabled = enabled
        self.baseURL = baseURL
        self.protocolOverride = protocolOverride
        self.defaultModel = defaultModel
        self.preserveExactURL = preserveExactURL
        self.claudeAuthHeader = claudeAuthHeader
        self.claudeDisableExperimentalBetas = claudeDisableExperimentalBetas
        self.codexWebSearch = codexWebSearch
        self.resolvedProtocol = resolvedProtocol
        self.discoveredModels = discoveredModels
    }
}

/// Persists non-secret relay settings per harness on the host.
public protocol HarnessRelayStore: Sendable {
    func relayConfig(for kind: AgentProviderKind) -> HarnessRelayConfig?
    func setRelayConfig(_ config: HarnessRelayConfig?, for kind: AgentProviderKind)
}

public final class UserDefaultsHarnessRelayStore: HarnessRelayStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix: String

    public init(defaults: UserDefaults = .standard, prefix: String = "mc.harness.relay.") {
        self.defaults = defaults
        self.prefix = prefix
    }

    public func relayConfig(for kind: AgentProviderKind) -> HarnessRelayConfig? {
        guard let data = defaults.data(forKey: prefix + kind.rawValue) else { return nil }
        return try? JSONDecoder().decode(HarnessRelayConfig.self, from: data)
    }

    public func setRelayConfig(_ config: HarnessRelayConfig?, for kind: AgentProviderKind) {
        let key = prefix + kind.rawValue
        guard let config else {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: key)
        }
    }
}

public final class InMemoryHarnessRelayStore: HarnessRelayStore, @unchecked Sendable {
    private let lock = NSLock()
    private var configs: [AgentProviderKind: HarnessRelayConfig] = [:]

    public init() {}

    public func relayConfig(for kind: AgentProviderKind) -> HarnessRelayConfig? {
        lock.withLock { configs[kind] }
    }

    public func setRelayConfig(_ config: HarnessRelayConfig?, for kind: AgentProviderKind) {
        lock.withLock { configs[kind] = config }
    }
}

/// Result of a lightweight one-shot probe against a relay's `/models` endpoint (never a proxy).
public struct RelayProbeResult: Equatable, Sendable {
    public var detectedProtocol: HarnessRelayProtocol?
    public var models: [String]

    public init(detectedProtocol: HarnessRelayProtocol? = nil, models: [String] = []) {
        self.detectedProtocol = detectedProtocol
        self.models = models
    }
}

/// Concrete, ready-to-write config specification for one harness's native config file.
public struct ResolvedRelaySpec: Equatable, Sendable {
    public let kind: AgentProviderKind
    public let displayHost: String
    public let effectiveURL: String
    public let effectiveProtocol: HarnessRelayProtocol
    public let configFilePath: String
    public let claudeAuthEnvVar: String?
    public let claudeDisableExperimentalBetas: Bool
    public let codexWireAPI: String?
    public let codexDisableWebSearch: Bool
    public let agyWireProtocol: String?
    public let openCodeNPM: String?
    public let dshAPI: String?
    public let defaultModel: String?
    public let models: [String]
}

public enum HarnessRelayError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedHarness(String)
    case invalidBaseURL(String)
    case missingAPIKey
    case configWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedHarness(let name): return "\(name) 不支持配置文件中转"
        case .invalidBaseURL(let raw): return "基础 URL 无效：\(raw.isEmpty ? "不能为空" : raw)"
        case .missingAPIKey: return "请输入中转站 API Key"
        case .configWriteFailed(let detail): return "写入配置文件失败：\(detail)"
        }
    }
}

/// Pure, deterministic protocol inference and URL normalization modeled directly after `cc-switch`.
public enum HarnessRelayResolver {
    /// Mirrors `cc-switch/src-tauri/src/codex_config.rs::CODEX_WEB_SEARCH_REJECT_HOSTS`.
    public static let codexWebSearchRejectHosts: [String] = [
        "xiaomimimo.com",
        "longcat.chat",
        "minimax.io",
        "minimax.cn",
        "minimaxi.com",
        "stepfun.com",
        "stepfun.ai",
        "qianfan.baidubce.com",
        "xf-yun.com",
        "bigmodel.cn",
        "z.ai",
    ]

    /// Mirrors `cc-switch/src-tauri/src/codex_config.rs::CODEX_WEB_SEARCH_REJECT_MODEL_PREFIXES`.
    public static let codexWebSearchRejectModelPrefixes: [String] = [
        "mimo", "longcat", "minimax", "qwen3-coder", "glm", "gemini",
    ]

    /// Hosts whose Anthropic-compatible endpoint lives at a known subpath when the user pastes only the root origin.
    private static let claudeKnownSubpaths: [(host: String, subpath: String)] = [
        ("api.deepseek.com", "/anthropic"),
        ("api.moonshot.cn", "/anthropic"),
        ("api.moonshot.ai", "/anthropic"),
        ("open.bigmodel.cn", "/api/anthropic"),
        ("api.z.ai", "/api/anthropic"),
        ("api.minimax.io", "/anthropic"),
        ("api.minimax.cn", "/anthropic"),
        ("api.minimaxi.com", "/anthropic"),
    ]

    private static let knownOpenAIHosts: [String] = [
        "openai.com",
        "openrouter.ai",
        "deepseek.com",
        "moonshot.cn",
        "moonshot.ai",
        "siliconflow.cn",
        "siliconflow.com",
        "groq.com",
        "together.xyz",
        "fireworks.ai",
        "bigmodel.cn",
        "z.ai",
        "minimax.io",
        "minimax.cn",
        "minimaxi.com",
        "dashscope.aliyuncs.com",
        "ark.cn-beijing.volces.com",
        "stepfun.com",
        "stepfun.ai",
        "longcat.chat",
        "xf-yun.com",
        "xiaomimimo.com",
    ]

    public static func configFileDescription(for kind: AgentProviderKind) -> String {
        switch kind {
        case .claudeCode: return "~/.claude/settings.json"
        case .codex: return "~/.codex/config.toml"
        case .antigravity: return "~/.gemini/config/config.json"
        case .deepSeekHarness: return "~/.dsh/profiles/{acp,web}/cordis.patch.yml"
        case .openCode: return "~/.config/opencode/opencode.json"
        case .nativeAPI, .interactiveShell: return ""
        }
    }

    /// Normalizes a user-pasted URL string (adds `https://` if missing, strips whitespace & trailing slashes).
    public static func sanitizeRawURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw HarnessRelayError.invalidBaseURL(raw) }
        let withScheme: String
        if trimmed.contains("://") {
            withScheme = trimmed
        } else {
            withScheme = "https://" + trimmed
        }
        guard let url = URL(string: withScheme),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            throw HarnessRelayError.invalidBaseURL(raw)
        }
        return url
    }

    /// Strips accidental leaf endpoint segments (`/v1/chat/completions`, `/v1/messages`, `/v1/responses`, `/models`, etc.).
    public static func stripLeafEndpoint(from rawURL: String) -> String {
        var s = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        let lower = s.lowercased()
        let leafSuffixes = [
            "/chat/completions",
            "/v1/messages",
            "/messages",
            "/v1/responses",
            "/responses",
            "/v1/models",
            "/v1beta/models",
            "/models",
        ]
        for suffix in leafSuffixes {
            if lower.hasSuffix(suffix) {
                let keepCount = s.count - suffix.count
                // Preserve `/v1` when stripping `/v1/chat/completions`? No — strip leaf cleanly and let per-agent rule add `/v1` if needed.
                s = String(s.prefix(keepCount))
                while s.hasSuffix("/") { s.removeLast() }
                break
            }
        }
        return s
    }

    public static func hostMatchesAny(_ host: String, candidates: [String]) -> Bool {
        let h = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        guard !h.isEmpty else { return false }
        return candidates.contains { cand in
            let c = cand.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return h == c || h.hasSuffix("." + c)
        }
    }

    public static func inferProtocol(
        for kind: AgentProviderKind,
        url: URL,
        apiKey: String,
        override: HarnessRelayProtocol,
        probe: RelayProbeResult? = nil
    ) -> HarnessRelayProtocol {
        let supported = HarnessRelayProtocol.supportedProtocols(for: kind).filter { $0 != .auto }
        if override != .auto, supported.contains(override) {
            return override
        }
        if let probed = probe?.detectedProtocol, supported.contains(probed) {
            return probed
        }

        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        switch kind {
        case .claudeCode:
            return .anthropic

        case .codex:
            // Codex 0.148+ natively speaks Responses API; `chat` is available via Advanced Options.
            return .openaiResponses

        case .antigravity:
            if hostMatchesAny(host, candidates: ["generativelanguage.googleapis.com", "googleapis.com"])
                || path.contains("v1beta")
                || path.contains("gemini")
                || key.hasPrefix("AIza") {
                return .geminiNative
            }
            if path.contains("/v1")
                || path.contains("/openai")
                || hostMatchesAny(host, candidates: knownOpenAIHosts)
                || key.hasPrefix("sk-") {
                return .openaiChat
            }
            return .geminiNative

        case .openCode:
            if hostMatchesAny(host, candidates: ["anthropic.com"])
                || path.contains("anthropic")
                || key.hasPrefix("sk-ant-") {
                return .anthropic
            }
            if hostMatchesAny(host, candidates: ["generativelanguage.googleapis.com", "googleapis.com"])
                || path.contains("v1beta")
                || path.contains("gemini")
                || key.hasPrefix("AIza") {
                return .geminiNative
            }
            if host == "api.openai.com" || path.contains("responses") {
                return .openaiResponses
            }
            return .openaiChat

        case .deepSeekHarness:
            if hostMatchesAny(host, candidates: ["anthropic.com"])
                || path.contains("anthropic")
                || key.hasPrefix("sk-ant-") {
                return .anthropic
            }
            if path.contains("responses") {
                return .openaiResponses
            }
            return .openaiChat

        case .nativeAPI, .interactiveShell:
            return .openaiChat
        }
    }

    /// Resolves `config` into concrete config-file values for `kind`.
    public static func resolve(
        for kind: AgentProviderKind,
        config: HarnessRelayConfig,
        apiKey: String,
        probe: RelayProbeResult? = nil
    ) throws -> ResolvedRelaySpec {
        guard HarnessRelayProtocol.supportsRelay(for: kind) else {
            throw HarnessRelayError.unsupportedHarness(kind.displayName)
        }
        let parsedURL = try sanitizeRawURL(config.baseURL)
        let host = parsedURL.host ?? config.baseURL
        let proto = inferProtocol(
            for: kind,
            url: parsedURL,
            apiKey: apiKey,
            override: config.protocolOverride,
            probe: probe
        )

        let effectiveURL = normalizeURL(
            parsedURL,
            for: kind,
            protocol: proto,
            preserveExactURL: config.preserveExactURL
        )

        let trimmedModel = config.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitModel = trimmedModel.isEmpty ? nil : trimmedModel

        var mergedModels: [String] = []
        if let explicitModel { mergedModels.append(explicitModel) }
        for m in (probe?.models ?? []) + config.discoveredModels {
            let t = m.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && !mergedModels.contains(t) {
                mergedModels.append(t)
            }
        }

        // OpenCode and DeepSeek Harness require at least one model entry in their config files.
        if (kind == .openCode || kind == .deepSeekHarness) && mergedModels.isEmpty {
            mergedModels = fallbackModels(for: kind, protocol: proto)
        }

        let claudeAuthVar: String?
        if kind == .claudeCode {
            switch config.claudeAuthHeader {
            case .auto:
                claudeAuthVar = hostMatchesAny(host, candidates: ["api.anthropic.com"])
                    ? "ANTHROPIC_API_KEY"
                    : "ANTHROPIC_AUTH_TOKEN"
            case .authToken:
                claudeAuthVar = "ANTHROPIC_AUTH_TOKEN"
            case .apiKey:
                claudeAuthVar = "ANTHROPIC_API_KEY"
            }
        } else {
            claudeAuthVar = nil
        }

        let codexWire: String?
        let codexDisableSearch: Bool
        if kind == .codex {
            codexWire = (proto == .openaiChat) ? "chat" : "responses"
            switch config.codexWebSearch {
            case .disabled:
                codexDisableSearch = true
            case .default:
                codexDisableSearch = false
            case .auto:
                let hostRejected = hostMatchesAny(host, candidates: codexWebSearchRejectHosts)
                let modelRejected = explicitModel.map(codexModelRejectsWebSearch) ?? false
                codexDisableSearch = hostRejected || modelRejected
            }
        } else {
            codexWire = nil
            codexDisableSearch = false
        }

        let agyWire: String? = (kind == .antigravity) ? (proto == .openaiChat ? "openai" : "genai") : nil

        let ocNPM: String?
        if kind == .openCode {
            switch proto {
            case .anthropic: ocNPM = "@ai-sdk/anthropic"
            case .openaiResponses: ocNPM = "@ai-sdk/openai"
            case .geminiNative: ocNPM = "@ai-sdk/google"
            default: ocNPM = "@ai-sdk/openai-compatible"
            }
        } else {
            ocNPM = nil
        }

        let dshAPI: String?
        if kind == .deepSeekHarness {
            switch proto {
            case .anthropic: dshAPI = "anthropic-messages"
            case .openaiResponses: dshAPI = "openai-responses"
            default: dshAPI = "openai-completions"
            }
        } else {
            dshAPI = nil
        }

        let resolvedDefaultModel: String?
        if let explicitModel {
            resolvedDefaultModel = explicitModel
        } else if kind == .openCode {
            resolvedDefaultModel = mergedModels.first
        } else {
            resolvedDefaultModel = nil
        }

        return ResolvedRelaySpec(
            kind: kind,
            displayHost: host,
            effectiveURL: effectiveURL,
            effectiveProtocol: proto,
            configFilePath: configFileDescription(for: kind),
            claudeAuthEnvVar: claudeAuthVar,
            claudeDisableExperimentalBetas: kind == .claudeCode ? config.claudeDisableExperimentalBetas : false,
            codexWireAPI: codexWire,
            codexDisableWebSearch: codexDisableSearch,
            agyWireProtocol: agyWire,
            openCodeNPM: ocNPM,
            dshAPI: dshAPI,
            defaultModel: resolvedDefaultModel,
            models: mergedModels
        )
    }

    public static func codexModelRejectsWebSearch(_ model: String) -> Bool {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lastSeg = lower.split(separator: "/").last.map(String.init) ?? lower
        return codexWebSearchRejectModelPrefixes.contains { lastSeg.hasPrefix($0) }
    }

    private static func normalizeURL(
        _ parsed: URL,
        for kind: AgentProviderKind,
        protocol proto: HarnessRelayProtocol,
        preserveExactURL: Bool
    ) -> String {
        var base = parsed.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if preserveExactURL { return base }

        base = stripLeafEndpoint(from: base)
        let host = (parsed.host ?? "").lowercased()

        switch kind {
        case .claudeCode:
            // Anthropic SDK appends `/v1/messages`; strip trailing `/v1` to avoid `/v1/v1/messages`.
            if base.lowercased().hasSuffix("/v1") {
                base = String(base.dropLast(3))
                while base.hasSuffix("/") { base.removeLast() }
            }
            if let u = URL(string: base), u.path.isEmpty || u.path == "/" {
                if let match = claudeKnownSubpaths.first(where: { host == $0.host }) {
                    base += match.subpath
                }
            }
            return base

        case .codex:
            if let u = URL(string: base), u.path.isEmpty || u.path == "/" {
                return base + "/v1"
            }
            return base

        case .antigravity:
            // Mirrors cc-switch `agy.rs::gateway_url`: agy appends `/v1/...` or `/v1beta/...` itself.
            for suffix in ["/v1beta", "/v1"] {
                if base.lowercased().hasSuffix(suffix) {
                    base = String(base.dropLast(suffix.count))
                    while base.hasSuffix("/") { base.removeLast() }
                    break
                }
            }
            return base

        case .openCode:
            if proto == .geminiNative {
                if let u = URL(string: base), u.path.isEmpty || u.path == "/" {
                    return base + "/v1beta"
                }
                return base
            }
            // Vercel AI SDK (`@ai-sdk/openai-compatible`, `@ai-sdk/openai`, `@ai-sdk/anthropic`) expects `/v1`
            // (see cc-switch `opencodeProviderPresets.ts`: e.g. `https://api.kimi.com/coding/v1`).
            if let u = URL(string: base) {
                let p = u.path.lowercased()
                if p.isEmpty || p == "/" || p == "/anthropic" || p == "/api/anthropic" {
                    return base + "/v1"
                }
            }
            return base

        case .deepSeekHarness:
            if proto == .anthropic {
                if base.lowercased().hasSuffix("/v1") {
                    base = String(base.dropLast(3))
                    while base.hasSuffix("/") { base.removeLast() }
                }
                return base
            }
            if let u = URL(string: base), u.path.isEmpty || u.path == "/" {
                return base + "/v1"
            }
            return base

        case .nativeAPI, .interactiveShell:
            return base
        }
    }

    private static func fallbackModels(for kind: AgentProviderKind, protocol proto: HarnessRelayProtocol) -> [String] {
        switch proto {
        case .anthropic:
            return ["claude-sonnet-4-5", "claude-opus-4-5"]
        case .geminiNative:
            return ["gemini-2.5-pro", "gemini-2.5-flash"]
        case .openaiResponses:
            return ["gpt-5-codex", "gpt-5"]
        case .openaiChat, .auto:
            return kind == .deepSeekHarness
                ? ["deepseek-chat", "deepseek-reasoner"]
                : ["gpt-5", "claude-sonnet-4-5", "deepseek-chat"]
        }
    }
}

/// Lightweight one-shot HTTP probe (NOT a proxy) that discovers available models & wire protocol
/// when the user saves a relay URL + key. Always fails gracefully so offline/non-standard relays still save.
public protocol HarnessRelayProbing: Sendable {
    func probe(for kind: AgentProviderKind, baseURL: String, apiKey: String) async -> RelayProbeResult
}

public struct URLSessionRelayProber: HarnessRelayProbing {
    public typealias Fetcher = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let fetcher: Fetcher

    public init(fetcher: Fetcher? = nil) {
        if let fetcher {
            self.fetcher = fetcher
        } else {
            self.fetcher = { req in
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 10
                config.timeoutIntervalForResource = 12
                let session = URLSession(configuration: config)
                defer { session.finishTasksAndInvalidate() }
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                return (data, http)
            }
        }
    }

    public func probe(for kind: AgentProviderKind, baseURL: String, apiKey: String) async -> RelayProbeResult {
        guard let parsed = try? HarnessRelayResolver.sanitizeRawURL(baseURL) else {
            return RelayProbeResult()
        }
        let cleaned = HarnessRelayResolver.stripLeafEndpoint(from: parsed.absoluteString)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        // Try Gemini `/v1beta/models` first only when probing Antigravity or OpenCode on a Gemini-looking URL/key.
        let looksGemini = (parsed.host ?? "").lowercased().contains("googleapis")
            || parsed.path.lowercased().contains("v1beta")
            || parsed.path.lowercased().contains("gemini")
            || key.hasPrefix("AIza")

        if (kind == .antigravity || kind == .openCode), looksGemini {
            if let models = await fetchGeminiModels(base: cleaned, apiKey: key), !models.isEmpty {
                return RelayProbeResult(detectedProtocol: .geminiNative, models: models)
            }
        }

        // Standard OpenAI / Anthropic `/v1/models` (including stripping known compatibility subpaths).
        let openAICandidates = openAIModelCandidates(from: cleaned)
        for url in openAICandidates {
            if let models = await fetchOpenAIModels(url: url, apiKey: key), !models.isEmpty {
                let inferredProto: HarnessRelayProtocol? = (kind == .antigravity) ? .openaiChat : nil
                return RelayProbeResult(detectedProtocol: inferredProto, models: models)
            }
        }

        // For Antigravity (or any relay that only exposes Gemini v1beta), try `/v1beta/models`.
        if !looksGemini {
            if let models = await fetchGeminiModels(base: cleaned, apiKey: key), !models.isEmpty {
                let inferredProto: HarnessRelayProtocol? = (kind == .antigravity || kind == .openCode) ? .geminiNative : nil
                return RelayProbeResult(detectedProtocol: inferredProto, models: models)
            }
        }

        return RelayProbeResult()
    }

    public func openAIModelCandidates(from cleanedBase: String) -> [URL] {
        var bases: [String] = [cleanedBase]
        // Mirrors cc-switch: also try stripping known compatibility subpaths (e.g. /anthropic, /codex, /openai, /coding).
        let compatSuffixes = ["/api/anthropic", "/anthropic", "/claude", "/codex", "/openai", "/coding", "/v1"]
        var cur = cleanedBase
        for _ in 0..<2 {
            var stripped = false
            for suf in compatSuffixes where cur.lowercased().hasSuffix(suf) {
                let next = String(cur.dropLast(suf.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !next.isEmpty, URL(string: next)?.host != nil, !bases.contains(next) {
                    bases.append(next)
                    cur = next
                    stripped = true
                    break
                }
            }
            if !stripped { break }
        }

        var urls: [String] = []
        func appendUnique(_ s: String) {
            if !urls.contains(s) { urls.append(s) }
        }
        for b in bases {
            let lower = b.lowercased()
            if lower.hasSuffix("/v1") || lower.hasSuffix("/v2") || lower.hasSuffix("/v4") || lower.hasSuffix("/v1beta") {
                appendUnique(b + "/models")
            } else {
                appendUnique(b + "/v1/models")
                appendUnique(b + "/models")
            }
        }
        return urls.compactMap(URL.init(string:))
    }

    private func fetchOpenAIModels(url: URL, apiKey: String) async -> [String]? {
        // Attempt 1: standard OpenAI Bearer header (single clean auth header).
        if let models = await fetchModelsRequest(url: url, headers: bearerHeaders(apiKey: apiKey)) {
            return models
        }
        // Attempt 2: Anthropic-style x-api-key + anthropic-version header (some relays require this).
        if !apiKey.isEmpty {
            let anthropicHeaders: [String: String] = [
                "x-api-key": apiKey,
                "anthropic-version": "2023-06-01",
            ]
            if let models = await fetchModelsRequest(url: url, headers: anthropicHeaders) {
                return models
            }
        }
        return nil
    }

    private func bearerHeaders(apiKey: String) -> [String: String] {
        guard !apiKey.isEmpty else { return [:] }
        return ["Authorization": "Bearer \(apiKey)"]
    }

    private func fetchModelsRequest(url: URL, headers: [String: String]) async -> [String]? {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("MobileCode/1.0", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        guard let (data, resp) = try? await fetcher(req), (200..<300).contains(resp.statusCode) else {
            return nil
        }
        let ids = Self.parseOpenAIModelIDs(from: data)
        return ids.isEmpty ? nil : ids
    }

    private func fetchGeminiModels(base: String, apiKey: String) async -> [String]? {
        var root = base
        for suffix in ["/v1beta", "/v1"] where root.lowercased().hasSuffix(suffix) {
            root = String(root.dropLast(suffix.count))
        }
        guard let url = URL(string: root + "/v1beta/models") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, resp) = try? await fetcher(req), (200..<300).contains(resp.statusCode) else {
            return nil
        }
        return Self.parseGeminiModelIDs(from: data)
    }

    public static func parseOpenAIModelIDs(from data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var ids: [String] = []
        func appendID(_ raw: String) {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("models/") { s = String(s.dropFirst(7)) }
            if !s.isEmpty && !ids.contains(s) { ids.append(s) }
        }
        func ingestArray(_ arr: [Any]) {
            for item in arr {
                if let str = item as? String {
                    appendID(str)
                } else if let dict = item as? [String: Any] {
                    if let id = dict["id"] as? String { appendID(id) }
                    else if let model = dict["model"] as? String { appendID(model) }
                    else if let name = dict["name"] as? String { appendID(name) }
                }
            }
        }
        if let arr = root as? [Any] {
            ingestArray(arr)
        } else if let obj = root as? [String: Any] {
            if let arr = obj["data"] as? [Any] {
                ingestArray(arr)
            } else if let nested = obj["data"] as? [String: Any], let arr = nested["models"] as? [Any] {
                ingestArray(arr)
            } else if let arr = obj["models"] as? [Any] {
                ingestArray(arr)
            }
        }
        return ids
    }

    public static func parseGeminiModelIDs(from data: Data) -> [String] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["models"] as? [[String: Any]] else { return [] }
        var ids: [String] = []
        for item in items {
            guard let rawName = item["name"] as? String else { continue }
            let id = rawName.hasPrefix("models/") ? String(rawName.dropFirst(7)) : rawName
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !ids.contains(trimmed) {
                ids.append(trimmed)
            }
        }
        return ids
    }
}
