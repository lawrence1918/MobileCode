import Foundation

/// Supported Agent execution harnesses across Layer 1 (Guest CLI) and Layer 4 (Host Native API).
public enum AgentProviderKind: String, Codable, CaseIterable, Sendable {
    case claudeCode = "claude-code"      // Anthropic official CLI in Debian guest
    case codex = "codex"                 // OpenAI official CLI in Debian guest
    case openCode = "opencode"           // OpenCode CLI (supports Gemini/Anthropic/OpenAI/etc.) in Debian guest
    case antigravity = "antigravity"     // Google Antigravity CLI (`agy`) in Debian guest
    case deepSeekHarness = "dsh"         // DeepSeek Harness (`dsh web`) in Debian guest
    case nativeAPI = "native-api"        // Zero-container-overhead Swift native loop (OpenRouter/DeepSeek/Gemini/MLX)
    case interactiveShell = "shell"      // Plain Debian bash/sh terminal session

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code (Anthropic)"
        case .codex: return "Codex CLI (OpenAI)"
        case .openCode: return "OpenCode (Multi-Provider)"
        case .antigravity: return "Antigravity CLI (Google)"
        case .deepSeekHarness: return "DeepSeek Harness (dsh)"
        case .nativeAPI: return "Native Swift API Engine"
        case .interactiveShell: return "Debian Shell"
        }
    }

    /// Whether this provider spawns a heavy Node.js / binary CLI inside the Debian VM.
    public var requiresGuestHarnessProcess: Bool {
        switch self {
        case .claudeCode, .codex, .openCode, .antigravity, .deepSeekHarness:
            return true
        case .nativeAPI, .interactiveShell:
            return false
        }
    }

    /// Whether this provider is driven via Agent Client Protocol (ACP) JSON-RPC instead of a raw interactive PTY,
    /// allowing streaming responses, tool calls, and permission approvals directly inside the chat window.
    public var usesACP: Bool {
        switch self {
        case .claudeCode, .codex, .openCode, .antigravity, .deepSeekHarness:
            return true
        case .nativeAPI, .interactiveShell:
            return false
        }
    }

    /// Estimated steady-state guest RAM usage in MB for budget planning & UI warnings.
    public var estimatedMemoryMB: Int {
        switch self {
        case .claudeCode: return 190
        case .codex: return 170
        case .openCode: return 110
        case .antigravity: return 150
        case .deepSeekHarness: return 220
        case .nativeAPI: return 15
        case .interactiveShell: return 12
        }
    }

    /// Default executable binary inside Debian ARM64 guest image.
    public var guestCommand: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        case .openCode: return "opencode"
        case .antigravity: return "agy"
        case .deepSeekHarness: return "dsh"
        case .nativeAPI: return ""
        case .interactiveShell: return "/bin/bash"
        }
    }

    /// Reasoning-effort levels the CLI / ACP server accepts, lowest first. Empty = no effort option.
    public var supportedEfforts: [String] {
        switch self {
        case .claudeCode, .antigravity: return ["low", "medium", "high", "xhigh", "max"]
        case .codex: return ["minimal", "low", "medium", "high", "xhigh"]
        case .deepSeekHarness: return ["off", "low", "high", "max"]
        default: return []
        }
    }

    /// Whether the provider supports selecting a model (CLI flag or ACP `session/set_config_option`).
    public var supportsModelFlag: Bool {
        switch self {
        case .claudeCode, .codex, .openCode, .antigravity, .deepSeekHarness: return true
        default: return false
        }
    }

    /// CLI flags selecting `model` / `effort` (nil or empty → CLI default).
    public func modelArgs(model: String?, effort: String?) -> [String] {
        var args: [String] = []
        let m = model?.trimmingCharacters(in: .whitespaces) ?? ""
        let e = effort?.trimmingCharacters(in: .whitespaces) ?? ""
        let effortOK = !e.isEmpty && supportedEfforts.contains(e)
        switch self {
        case .claudeCode, .antigravity:
            if !m.isEmpty { args += ["--model", m] }
            if effortOK { args += ["--effort", e] }
        case .codex:
            if !m.isEmpty { args += ["-m", m] }
            if effortOK { args += ["-c", "model_reasoning_effort=\"\(e)\""] }
        case .openCode:
            if !m.isEmpty { args += ["--model", m] }
        default:
            break
        }
        return args
    }

    /// Guest port `dsh web` listens on (loopback; PID 1's loopfwd relay makes it reachable).
    public static let dshWebPort: UInt16 = 3080

    /// Executable + argv used to start this provider's harness process in the guest.
    /// `extraArgs` (model flags, handoff prompts) are appended where the CLI accepts them.
    public func launchCommand(extraArgs: [String] = []) -> (command: String, args: [String]) {
        switch self {
        case .deepSeekHarness:
            // dsh has no terminal UI; its interactive surface is the local web app, opened in the
            // media panel once the port is forwarded. Some arm64 Node builds need --expose-internals.
            let port = Self.dshWebPort
            let script = """
            dsh web --host 127.0.0.1 --port \(port) || { echo "[mobilecode] retrying with node --expose-internals"; \
            exec node --expose-internals "$(readlink -f "$(command -v dsh)")" web --host 127.0.0.1 --port \(port); }
            """
            return ("/bin/bash", ["-lc", script])
        default:
            return (guestCommand, extraArgs)
        }
    }
}

public enum HarnessRuntimeState: String, Codable, Equatable, Sendable {
    case idle
    case starting
    case active
    case frozen       // Suspended via SIGSTOP by Restricted-Active Scheduler
    case recycled     // Gracefully terminated to reclaim memory (transcript preserved for resume)
    case exited
}

public enum MessageRole: String, Codable, Equatable, Sendable {
    case system
    case user
    case assistant
    case tool
}

/// Canonical, provider-agnostic message stored by the t3code-style Control Plane.
/// Enables seamless handoff between different LLM vendors (e.g. OpenAI Codex -> Anthropic Claude -> Gemini)
/// within the exact same session thread and Git worktree.
public struct CanonicalMessage: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let role: MessageRole
    public let provider: AgentProviderKind
    public let modelID: String?
    public let content: String
    public let toolName: String?
    public let toolCallID: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        role: MessageRole,
        provider: AgentProviderKind,
        modelID: String? = nil,
        content: String,
        toolName: String? = nil,
        toolCallID: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.provider = provider
        self.modelID = modelID
        self.content = content
        self.toolName = toolName
        self.toolCallID = toolCallID
        self.createdAt = createdAt
    }
}

/// Record of a cross-provider session handoff event in a thread's timeline.
public struct ProviderHandoffRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let fromProvider: AgentProviderKind
    public let toProvider: AgentProviderKind
    public let targetModelID: String?
    public let reason: String?
    public let handoffSummary: String
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        fromProvider: AgentProviderKind,
        toProvider: AgentProviderKind,
        targetModelID: String? = nil,
        reason: String? = nil,
        handoffSummary: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.fromProvider = fromProvider
        self.toProvider = toProvider
        self.targetModelID = targetModelID
        self.reason = reason
        self.handoffSummary = handoffSummary
        self.timestamp = timestamp
    }
}

/// Unified coding session managed by Layer 4 Control Plane (decoupled from any single LLM/CLI process).
public struct AgentSession: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var title: String
    public var repositoryPath: String
    public var worktreePath: String
    public var guestWorktreePath: String
    public var gitBranch: String
    public var activeProvider: AgentProviderKind
    public var activeModelID: String?
    /// Reasoning effort passed to the CLI or ACP config (`--effort` / `model_reasoning_effort` / `reasoning_effort`); nil = default.
    public var reasoningEffort: String?
    /// Per-session t3code-style runtime permission mode; nil = inherits app default.
    public var runtimeMode: AgentRuntimeMode?
    public var runtimeState: HarnessRuntimeState
    public var guestPID: Int?
    public var messages: [CanonicalMessage]
    public var handoffHistory: [ProviderHandoffRecord]
    public var createdAt: Date
    public var lastActiveAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        repositoryPath: String,
        worktreePath: String,
        guestWorktreePath: String,
        gitBranch: String,
        activeProvider: AgentProviderKind,
        activeModelID: String? = nil,
        reasoningEffort: String? = nil,
        runtimeMode: AgentRuntimeMode? = nil,
        runtimeState: HarnessRuntimeState = .idle,
        guestPID: Int? = nil,
        messages: [CanonicalMessage] = [],
        handoffHistory: [ProviderHandoffRecord] = [],
        createdAt: Date = Date(),
        lastActiveAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.repositoryPath = repositoryPath
        self.worktreePath = worktreePath
        self.guestWorktreePath = guestWorktreePath
        self.gitBranch = gitBranch
        self.activeProvider = activeProvider
        self.activeModelID = activeModelID
        self.reasoningEffort = reasoningEffort
        self.runtimeMode = runtimeMode
        self.runtimeState = runtimeState
        self.guestPID = guestPID
        self.messages = messages
        self.handoffHistory = handoffHistory
        self.createdAt = createdAt
        self.lastActiveAt = lastActiveAt
    }
}
