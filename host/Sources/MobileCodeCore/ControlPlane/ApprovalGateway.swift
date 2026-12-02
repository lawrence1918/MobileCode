import Foundation

/// t3code-style runtime permission mode controlling when an agent may edit files or run commands.
/// Ordered from strictest (`approvalRequired`) to most permissive (`fullAccess`).
public enum AgentRuntimeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Supervised: ask before every command and file change (reads auto-allowed).
    case approvalRequired = "approval-required"
    /// Auto-accept edits: auto-approve file changes inside the workspace, ask before commands and other actions.
    case autoAcceptEdits = "auto-accept-edits"
    /// Auto: auto-approve routine low-risk commands & workspace edits, ask before higher-risk commands.
    case auto = "auto"
    /// Full access: allow commands and file edits without prompts.
    case fullAccess = "full-access"

    public var id: String { rawValue }

    public var rank: Int {
        switch self {
        case .approvalRequired: return 0
        case .autoAcceptEdits: return 1
        case .auto: return 2
        case .fullAccess: return 3
        }
    }

    public func isAbove(_ ceiling: AgentRuntimeMode) -> Bool {
        rank > ceiling.rank
    }

    /// Best-fit legacy `SecurityPolicyLevel` representation.
    public var legacyPolicyLevel: SecurityPolicyLevel {
        switch self {
        case .approvalRequired: return .supervised
        case .autoAcceptEdits, .auto: return .balanced
        case .fullAccess: return .autoAccept
        }
    }
}

public enum SecurityPolicyLevel: String, Codable, CaseIterable, Sendable {
    /// Prompt user for every shell execution, file write, file delete, and git push.
    case supervised
    /// Auto-approve read-only / low-risk commands (e.g. `git status`, `ls`, `pytest`), prompt for writes & medium+ risk.
    case balanced
    /// Auto-approve most actions; still blocks/prompts catastrophic commands (`rm -rf /`, `dd`, `mkfs`).
    case autoAccept

    public var runtimeMode: AgentRuntimeMode {
        switch self {
        case .supervised: return .approvalRequired
        case .balanced: return .auto
        case .autoAccept: return .fullAccess
        }
    }
}

public enum ActionRiskLevel: String, Codable, Comparable, Sendable {
    case low
    case medium
    case high
    case critical

    private var rank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        case .critical: return 3
        }
    }

    public static func < (lhs: ActionRiskLevel, rhs: ActionRiskLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct PendingApproval: Identifiable, Equatable, Sendable {
    public let id: String
    public let sessionID: String
    public let actionType: String
    public let command: String?
    public let filePath: String?
    public let cwd: String?
    public let riskLevel: ActionRiskLevel
    public let riskReasons: [String]
    public let requestedAt: Date

    public init(
        id: String,
        sessionID: String,
        actionType: String,
        command: String?,
        filePath: String?,
        cwd: String?,
        riskLevel: ActionRiskLevel,
        riskReasons: [String],
        requestedAt: Date = Date()
    ) {
        self.id = id
        self.sessionID = sessionID
        self.actionType = actionType
        self.command = command
        self.filePath = filePath
        self.cwd = cwd
        self.riskLevel = riskLevel
        self.riskReasons = riskReasons
        self.requestedAt = requestedAt
    }
}

/// Static risk classifier for shell commands and filesystem operations before executing inside Guest OS.
public enum CommandRiskAnalyzer {
    public static func evaluate(_ req: ApprovalRequestPayload) -> (risk: ActionRiskLevel, reasons: [String]) {
        var risk: ActionRiskLevel = .low
        var reasons: [String] = []

        if let path = req.filePath, !path.isEmpty {
            if !path.hasPrefix("/workspace") && !path.hasPrefix("./") && path.hasPrefix("/") {
                risk = max(risk, .high)
                reasons.append("Targets path outside /workspace (\(path))")
            }
            if path.contains(".ssh") || path.contains(".claude") || path.contains(".codex") || path.hasSuffix(".env") {
                risk = max(risk, .high)
                reasons.append("Touches sensitive credential or secret file")
            }
        }

        switch req.actionType {
        case "file_delete":
            risk = max(risk, .medium)
            reasons.append("Deletes files from workspace")
        case "file_write":
            risk = max(risk, .medium)
            reasons.append("Modifies workspace files")
        case "git_push":
            risk = max(risk, .high)
            reasons.append("Pushes commits to remote repository")
        case "network":
            risk = max(risk, .medium)
            reasons.append("Initiates external network request")
        default:
            break
        }

        if let cmd = req.command?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
            let lowered = cmd.lowercased()

            let criticalPatterns: [(String, String)] = [
                (#"rm\s+-[a-z]*r[a-z]*f[a-z]*\s+/(?:\s|$|\*)"#, "Recursive force-delete targeting root filesystem"),
                (#"mkfs\.|dd\s+if=.*of=/dev/"#, "Raw block device overwrite"),
                (#":\(\)\s*\{\s*:\|:\s*&\s*\}\s*;:"#, "Fork bomb detected"),
                (#"(?:curl|wget)[^|\n]+\|\s*(?:ba)?sh"#, "Remote script piped directly to shell"),
            ]
            for (pattern, msg) in criticalPatterns {
                if lowered.range(of: pattern, options: .regularExpression) != nil {
                    risk = .critical
                    reasons.append(msg)
                }
            }

            let highPatterns: [(String, String)] = [
                (#"\brm\s+-[a-z]*r"#, "Recursive file deletion"),
                (#"\bgit\s+push\b.*(?:--force|-f)"#, "Force push to Git remote"),
                (#"\bgit\s+reset\s+--hard\b"#, "Destructive git reset --hard"),
                (#"\bsudo\b|\bchmod\s+777\b"#, "Privilege escalation or insecure permissions"),
                (#"\bkill\s+-9\b|\bpkill\b"#, "Forceful process termination"),
            ]
            for (pattern, msg) in highPatterns {
                if lowered.range(of: pattern, options: .regularExpression) != nil {
                    risk = max(risk, .high)
                    reasons.append(msg)
                }
            }

            if risk == .low {
                let safePrefixes = [
                    "ls", "pwd", "cat", "head", "tail", "rg", "grep", "find", "wc",
                    "git status", "git diff", "git log", "git branch",
                    "npm test", "pytest", "go test", "swift test", "cargo test", "node -v", "python3 --version"
                ]
                let isExplicitlySafe = safePrefixes.contains { lowered == $0 || lowered.hasPrefix($0 + " ") }
                if !isExplicitlySafe {
                    risk = .medium
                    reasons.append("Executes shell command")
                }
            }
        }

        if reasons.isEmpty {
            reasons.append("Read-only / low-risk inspection command")
        }
        return (risk, reasons)
    }
}

/// Layer 4 Permission & High-Risk Command Approval Gateway:
/// Evaluates ACP `approval.request` calls against user security level (`supervised`, `balanced`, `autoAccept`).
/// Suspends guest execution asynchronously until the user approves/denies via SwiftUI card or iOS Notification.
public actor ApprovalGateway {
    public private(set) var policy: SecurityPolicyLevel
    public private(set) var defaultRuntimeMode: AgentRuntimeMode
    private var sessionRuntimeModes: [String: AgentRuntimeMode] = [:]
    /// Per-session remembered approvals (`sessionID -> Set<actionType>`) granted via "Allow for session".
    private var sessionGrants: [String: Set<String>] = [:]
    private let notifications: LocalNotificationDispatcher?
    private var isAppInBackground = false

    private var pending: [String: PendingApproval] = [:]
    private var waiters: [String: CheckedContinuation<ApprovalDecisionPayload, Never>] = [:]
    private var streamContinuations: [UUID: AsyncStream<[PendingApproval]>.Continuation] = [:]

    public init(
        policy: SecurityPolicyLevel = .supervised,
        runtimeMode: AgentRuntimeMode? = nil,
        notifications: LocalNotificationDispatcher? = nil
    ) {
        self.policy = policy
        self.defaultRuntimeMode = runtimeMode ?? policy.runtimeMode
        self.notifications = notifications
    }

    public func setPolicy(_ newPolicy: SecurityPolicyLevel) {
        self.policy = newPolicy
        self.defaultRuntimeMode = newPolicy.runtimeMode
    }

    public func setDefaultRuntimeMode(_ mode: AgentRuntimeMode) {
        self.defaultRuntimeMode = mode
        self.policy = mode.legacyPolicyLevel
    }

    public func setRuntimeMode(_ mode: AgentRuntimeMode?, forSession sessionID: String) {
        if let mode {
            sessionRuntimeModes[sessionID] = mode
        } else {
            sessionRuntimeModes.removeValue(forKey: sessionID)
        }
    }

    public func effectiveRuntimeMode(forSession sessionID: String) -> AgentRuntimeMode {
        sessionRuntimeModes[sessionID] ?? defaultRuntimeMode
    }

    public func hasSessionGrant(sessionID: String, actionType: String) -> Bool {
        sessionGrants[sessionID]?.contains(actionType) == true
    }

    /// Immediately denies and unblocks any pending approval waiters belonging to `sessionID`.
    public func cancelPendingApprovals(forSession sessionID: String, reason: String = "Turn cancelled") {
        let matchingIDs = pending.values.filter { $0.sessionID == sessionID }.map(\.id)
        for id in matchingIDs {
            _ = resolve(requestID: id, approved: false, rememberForSession: false, reason: reason)
        }
    }

    public func clearSession(_ sessionID: String) {
        cancelPendingApprovals(forSession: sessionID, reason: "Session closed")
        sessionRuntimeModes.removeValue(forKey: sessionID)
        sessionGrants.removeValue(forKey: sessionID)
    }

    public func setAppInBackground(_ inBackground: Bool) {
        self.isAppInBackground = inBackground
    }

    public func pendingApprovalsStream() -> AsyncStream<[PendingApproval]> {
        let id = UUID()
        let snapshot = currentPendingApprovals()
        return AsyncStream { continuation in
            continuation.yield(snapshot)
            streamContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id: id) }
            }
        }
    }

    public func currentPendingApprovals() -> [PendingApproval] {
        pending.values.sorted { $0.requestedAt < $1.requestedAt }
    }

    /// Checks whether a candidate file path stays strictly inside `cwd` (or `/workspace`) without traversal
    /// or touching sensitive credential paths — mirrors `t3code/packages/provider-acp/src/server/clientPolicy.ts`.
    public static func isPathWithinWorkspace(_ rawPath: String?, cwd: String) -> Bool {
        guard let raw = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, !raw.contains("\0") else {
            return false
        }
        if raw.hasPrefix("~") || raw.contains("\\") { return false }
        let lowered = raw.lowercased()
        let sensitive = [".ssh", ".claude", ".codex", ".gemini", ".dsh", ".env"]
        if sensitive.contains(where: { lowered.contains($0) }) { return false }

        let base = URL(fileURLWithPath: cwd).standardizedFileURL
        let resolved: URL
        if raw.hasPrefix("/") {
            resolved = URL(fileURLWithPath: raw).standardizedFileURL
        } else {
            resolved = base.appendingPathComponent(raw).standardizedFileURL
        }
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        return resolved.path == base.path || resolved.path.hasPrefix(basePath)
    }

    /// Evaluate an inbound `approval.request` (from Guest ACP hook OR Native Swift Agent Engine).
    /// May auto-approve immediately based on effective runtime mode / session grant, or suspend until
    /// `resolve(requestID:approved:rememberForSession:reason:)` is called.
    public func evaluate(
        _ request: ApprovalRequestPayload,
        forcePrompt: Bool = false,
        timeoutSeconds: TimeInterval = 300
    ) async -> ApprovalDecisionPayload {
        let (risk, reasons) = CommandRiskAnalyzer.evaluate(request)
        let mode = effectiveRuntimeMode(forSession: request.sessionID)

        if !forcePrompt {
            if risk < .critical, hasSessionGrant(sessionID: request.sessionID, actionType: request.actionType) {
                return ApprovalDecisionPayload(
                    requestID: request.requestID,
                    approved: true,
                    reason: "Auto-approved by session grant (\(request.actionType))"
                )
            }
            if shouldAutoApprove(request: request, risk: risk, mode: mode) {
                return ApprovalDecisionPayload(
                    requestID: request.requestID,
                    approved: true,
                    reason: "Auto-approved by \(mode.rawValue) mode (risk=\(risk.rawValue))"
                )
            }
        } else if risk < .critical, hasSessionGrant(sessionID: request.sessionID, actionType: request.actionType) {
            return ApprovalDecisionPayload(
                requestID: request.requestID,
                approved: true,
                reason: "Auto-approved by session grant (\(request.actionType))"
            )
        }

        let item = PendingApproval(
            id: request.requestID,
            sessionID: request.sessionID,
            actionType: request.actionType,
            command: request.command,
            filePath: request.filePath,
            cwd: request.cwd,
            riskLevel: risk,
            riskReasons: reasons
        )
        pending[item.id] = item
        broadcastPending()

        if isAppInBackground, let notifications {
            let desc = request.command ?? request.filePath ?? request.actionType
            await notifications.dispatch(RecallNotificationPayload(
                kind: .approvalRequired,
                title: "Approval Required (\(risk.rawValue.uppercased()))",
                body: "Agent wants to run: \(desc)",
                sessionID: request.sessionID,
                approvalRequestID: request.requestID
            ))
        }

        return await withCheckedContinuation { continuation in
            waiters[item.id] = continuation
            if timeoutSeconds > 0 {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    await self?.resolve(
                        requestID: item.id,
                        approved: false,
                        reason: "Approval request timed out after \(Int(timeoutSeconds))s"
                    )
                }
            }
        }
    }

    /// Called by the SwiftUI Approval Card or iOS Notification Action handler to unblock the waiting Agent.
    @discardableResult
    public func resolve(
        requestID: String,
        approved: Bool,
        rememberForSession: Bool = false,
        reason: String? = nil
    ) -> Bool {
        guard let continuation = waiters.removeValue(forKey: requestID) else {
            return false
        }
        let removed = pending.removeValue(forKey: requestID)
        if approved, rememberForSession, let item = removed {
            sessionGrants[item.sessionID, default: []].insert(item.actionType)
        }
        broadcastPending()

        let defaultReason: String
        if approved {
            defaultReason = rememberForSession ? "Approved for session by user" : "Approved by user"
        } else {
            defaultReason = "Denied by user"
        }
        let decision = ApprovalDecisionPayload(
            requestID: requestID,
            approved: approved,
            reason: reason ?? defaultReason
        )
        continuation.resume(returning: decision)
        return true
    }

    private func shouldAutoApprove(request: ApprovalRequestPayload, risk: ActionRiskLevel, mode: AgentRuntimeMode) -> Bool {
        switch mode {
        case .approvalRequired:
            return false
        case .autoAcceptEdits:
            if risk == .low { return true }
            let isEdit = request.actionType == "file_write" || request.actionType == "file_delete"
            if isEdit, let cwd = request.cwd, Self.isPathWithinWorkspace(request.filePath, cwd: cwd) {
                return true
            }
            return false
        case .auto:
            if risk == .low { return true }
            let isEdit = request.actionType == "file_write" || request.actionType == "file_delete"
            if isEdit, let cwd = request.cwd, Self.isPathWithinWorkspace(request.filePath, cwd: cwd) {
                return true
            }
            return false
        case .fullAccess:
            // Even in full-access, catastrophic root-fs destruction commands remain gated.
            return risk < .critical
        }
    }

    private func broadcastPending() {
        let list = currentPendingApprovals()
        for cont in streamContinuations.values {
            cont.yield(list)
        }
    }

    private func removeSubscriber(id: UUID) {
        streamContinuations.removeValue(forKey: id)
    }
}
