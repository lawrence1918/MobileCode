import Foundation

/// Structured context packet transferred when handing off an active coding session between
/// different LLM vendors (e.g., OpenAI Codex -> Anthropic Claude Code -> Google Gemini / OpenCode -> Native Swift API).
public struct HandoffContextPacket: Codable, Equatable, Sendable {
    public let sessionID: String
    public let fromProvider: AgentProviderKind
    public let toProvider: AgentProviderKind
    public let targetModelID: String?
    public let gitBranch: String
    public let guestWorktreePath: String
    public let changedFilesSummary: [String]
    public let recentTranscript: [CanonicalMessage]
    public let renderedBootstrapPrompt: String

    public init(
        sessionID: String,
        fromProvider: AgentProviderKind,
        toProvider: AgentProviderKind,
        targetModelID: String?,
        gitBranch: String,
        guestWorktreePath: String,
        changedFilesSummary: [String],
        recentTranscript: [CanonicalMessage],
        renderedBootstrapPrompt: String
    ) {
        self.sessionID = sessionID
        self.fromProvider = fromProvider
        self.toProvider = toProvider
        self.targetModelID = targetModelID
        self.gitBranch = gitBranch
        self.guestWorktreePath = guestWorktreePath
        self.changedFilesSummary = changedFilesSummary
        self.recentTranscript = recentTranscript
        self.renderedBootstrapPrompt = renderedBootstrapPrompt
    }
}

/// t3code-inspired Cross-Provider Session Handoff Coordinator.
/// Decouples session identity, Git worktree state, and conversation history from any single vendor CLI,
/// allowing seamless mid-task handoffs (e.g. ChatGPT/Codex <-> Claude <-> Gemini) without losing context.
public enum ProviderHandoffCoordinator {
    /// Build a compact, lossless handoff context bundle and bootstrap prompt for the target provider.
    public static func buildHandoffPacket(
        session: AgentSession,
        targetProvider: AgentProviderKind,
        targetModelID: String?,
        currentDiffs: [FileDiff],
        maxMessages: Int = 20,
        userHandoffNote: String? = nil
    ) -> HandoffContextPacket {
        let recent = Array(session.messages.suffix(maxMessages))
        let changedFiles = currentDiffs.map { diff in
            "[\(diff.status.rawValue)] \(diff.displayPath) (+\(diff.additions)/-\(diff.deletions))"
        }

        var promptLines: [String] = [
            "=== MOBILECODE CROSS-PROVIDER SESSION HANDOFF ===",
            "Session ID: \(session.id)",
            "Task Title: \(session.title)",
            "Previous Provider: \(session.activeProvider.displayName)\(session.activeModelID.map { " (\($0))" } ?? "")",
            "New Provider: \(targetProvider.displayName)\(targetModelID.map { " (\($0))" } ?? "")",
            "Git Branch: \(session.gitBranch)",
            "Worktree Path: \(session.guestWorktreePath)",
            ""
        ]

        if let note = userHandoffNote, !note.isEmpty {
            promptLines.append("User Handoff Instruction: \(note)")
            promptLines.append("")
        }

        if !changedFiles.isEmpty {
            promptLines.append("Modified Files in Current Worktree:")
            for f in changedFiles {
                promptLines.append("  - \(f)")
            }
            promptLines.append("")
        }

        if !recent.isEmpty {
            promptLines.append("Conversation History Digest (most recent \(recent.count) turns):")
            for msg in recent {
                let snippet = msg.content.count > 1200
                    ? String(msg.content.prefix(1200)) + "... [truncated]"
                    : msg.content
                promptLines.append("[\(msg.role.rawValue.uppercased()) via \(msg.provider.rawValue)]: \(snippet)")
            }
            promptLines.append("")
        }

        promptLines.append("Continue seamlessly from the current workspace state without redoing completed edits.")

        return HandoffContextPacket(
            sessionID: session.id,
            fromProvider: session.activeProvider,
            toProvider: targetProvider,
            targetModelID: targetModelID,
            gitBranch: session.gitBranch,
            guestWorktreePath: session.guestWorktreePath,
            changedFilesSummary: changedFiles,
            recentTranscript: recent,
            renderedBootstrapPrompt: promptLines.joined(separator: "\n")
        )
    }

    /// Build CLI launch arguments & environment variables tailored to each guest CLI so the target
    /// provider boots straight into the handed-off context.
    public static func launchSpec(
        for packet: HandoffContextPacket,
        handoffPromptFileGuestPath: String?
    ) -> (args: [String], env: [String: String]) {
        var env: [String: String] = [
            "MOBILECODE_HANDOFF_FROM": packet.fromProvider.rawValue,
            "MOBILECODE_GIT_BRANCH": packet.gitBranch,
        ]
        if let promptFile = handoffPromptFileGuestPath {
            env["MOBILECODE_HANDOFF_CONTEXT_FILE"] = promptFile
        }

        // Model / effort flags are added by `AgentControlPlane.activateSession` from the session.
        switch packet.toProvider {
        case .claudeCode:
            var args: [String] = []
            if let promptFile = handoffPromptFileGuestPath {
                args += ["--append-system-prompt", "Read handoff context at \(promptFile) before proceeding."]
            }
            return (args, env)

        case .codex, .openCode:
            return ([], env)

        case .antigravity, .deepSeekHarness, .nativeAPI, .interactiveShell:
            return ([], env)
        }
    }
}
