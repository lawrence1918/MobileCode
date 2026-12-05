import Foundation

/// Errors raised by the Agent Client Protocol (ACP) runtime and guest bridge.
public enum ACPClientError: Error, Equatable, Sendable, LocalizedError {
    case bridgeUnavailable(String)
    case connectionFailed(String)
    case spawnFailed(String)
    case authRequired(String)
    case rpcError(code: Int, message: String)
    case timeout(String)
    case protocolError(String)
    case disconnected(String)
    case sessionNotStarted

    public var errorDescription: String? {
        switch self {
        case .bridgeUnavailable(let detail): return "ACP 桥接不可用：\(detail)"
        case .connectionFailed(let detail): return "无法连接 ACP 桥接：\(detail)"
        case .spawnFailed(let detail): return "无法启动 ACP Agent：\(detail)"
        case .authRequired(let detail): return "Agent 需要登录认证：\(detail)"
        case .rpcError(let code, let message): return "ACP 错误 (\(code))：\(message)"
        case .timeout(let method): return "ACP 请求超时：\(method)"
        case .protocolError(let detail): return "ACP 协议错误：\(detail)"
        case .disconnected(let detail): return detail.isEmpty ? "ACP 连接已断开" : "ACP 连接已断开：\(detail)"
        case .sessionNotStarted: return "ACP 会话尚未初始化"
        }
    }
}

/// JSON-RPC 2.0 request identifier (ACP agents may emit either integer or string IDs).
public enum ACPJSONRPCID: Codable, Hashable, Sendable, CustomStringConvertible {
    case int(Int64)
    case string(String)

    public var description: String {
        switch self {
        case .int(let n): return String(n)
        case .string(let s): return s
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Int64.self) {
            self = .int(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "JSON-RPC id must be int or string")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .int(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        }
    }
}

/// Raw ACP JSON-RPC 2.0 wire envelope (newline-delimited JSON over stdio / TCP bridge).
public struct ACPWireMessage: Codable, Equatable, Sendable {
    public let jsonrpc: String?
    public let id: ACPJSONRPCID?
    public let method: String?
    public let params: JSONValue?
    public let result: JSONValue?
    public let error: RPCErrorPayload?

    public init(
        jsonrpc: String? = "2.0",
        id: ACPJSONRPCID? = nil,
        method: String? = nil,
        params: JSONValue? = nil,
        result: JSONValue? = nil,
        error: RPCErrorPayload? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
        self.result = result
        self.error = error
    }

    public var isRequest: Bool { method != nil && id != nil }
    public var isNotification: Bool { method != nil && id == nil }
    public var isResponse: Bool { method == nil && id != nil }
}

// MARK: - ACP Handshake & Configuration Models (v1 & v2 compatible)

public struct ACPAgentInfo: Equatable, Sendable {
    public let name: String
    public let title: String?
    public let version: String?

    public init(name: String, title: String? = nil, version: String? = nil) {
        self.name = name
        self.title = title
        self.version = version
    }
}

public struct ACPAuthMethod: Equatable, Sendable {
    public let id: String
    public let name: String
    public let type: String?

    public init(id: String, name: String, type: String? = nil) {
        self.id = id
        self.name = name
        self.type = type
    }
}

public struct ACPInitializeInfo: Equatable, Sendable {
    public let protocolVersion: Int
    public let agentInfo: ACPAgentInfo?
    public let authMethods: [ACPAuthMethod]
    public let supportsLoadSession: Bool
    public let supportsResumeSession: Bool

    public init(
        protocolVersion: Int,
        agentInfo: ACPAgentInfo? = nil,
        authMethods: [ACPAuthMethod] = [],
        supportsLoadSession: Bool = false,
        supportsResumeSession: Bool = false
    ) {
        self.protocolVersion = protocolVersion
        self.agentInfo = agentInfo
        self.authMethods = authMethods
        self.supportsLoadSession = supportsLoadSession
        self.supportsResumeSession = supportsResumeSession
    }
}

public struct ACPSelectChoice: Equatable, Sendable, Identifiable {
    public var id: String { value }
    public let value: String
    public let name: String
    public let description: String?

    public init(value: String, name: String, description: String? = nil) {
        self.value = value
        self.name = name
        self.description = description
    }
}

public struct ACPConfigOption: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let category: String?
    public let type: String
    public let currentValue: String
    public let options: [ACPSelectChoice]

    public init(
        id: String,
        name: String,
        category: String? = nil,
        type: String = "select",
        currentValue: String = "",
        options: [ACPSelectChoice] = []
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.type = type
        self.currentValue = currentValue
        self.options = options
    }
}

public struct ACPModeInfo: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let description: String?

    public init(id: String, name: String, description: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
    }
}

public struct ACPModeState: Equatable, Sendable {
    public let currentModeID: String
    public let availableModes: [ACPModeInfo]

    public init(currentModeID: String, availableModes: [ACPModeInfo]) {
        self.currentModeID = currentModeID
        self.availableModes = availableModes
    }
}

public struct ACPSessionSetupInfo: Equatable, Sendable {
    public let sessionID: String
    public let initialize: ACPInitializeInfo
    public let configOptions: [ACPConfigOption]
    public let modes: ACPModeState?
    public let availableModels: [ACPSelectChoice]
    public let currentModelID: String?

    public init(
        sessionID: String,
        initialize: ACPInitializeInfo,
        configOptions: [ACPConfigOption] = [],
        modes: ACPModeState? = nil,
        availableModels: [ACPSelectChoice] = [],
        currentModelID: String? = nil
    ) {
        self.sessionID = sessionID
        self.initialize = initialize
        self.configOptions = configOptions
        self.modes = modes
        self.availableModels = availableModels
        self.currentModelID = currentModelID
    }
}

// MARK: - ACP Tool Calls, Plan & Permissions

public enum ACPToolCallStatus: String, Codable, Equatable, Sendable {
    case pending
    case inProgress
    case completed
    case failed
}

public struct ACPToolCallState: Equatable, Sendable, Identifiable {
    public var id: String { toolCallID }
    public let toolCallID: String
    public var title: String
    public var kind: String
    public var status: ACPToolCallStatus
    public var detail: String
    public var command: String?
    public var filePaths: [String]

    public init(
        toolCallID: String,
        title: String,
        kind: String = "other",
        status: ACPToolCallStatus = .inProgress,
        detail: String = "",
        command: String? = nil,
        filePaths: [String] = []
    ) {
        self.toolCallID = toolCallID
        self.title = title
        self.kind = kind
        self.status = status
        self.detail = detail
        self.command = command
        self.filePaths = filePaths
    }
}

public struct ACPPlanEntry: Equatable, Sendable, Identifiable {
    public let id: String
    public let content: String
    public let status: String

    public init(id: String = UUID().uuidString, content: String, status: String) {
        self.id = id
        self.content = content
        self.status = status
    }
}

public struct ACPPermissionOption: Equatable, Sendable {
    public let optionID: String
    public let name: String
    public let kind: String // allow_once | allow_always | reject_once | reject_always

    public init(optionID: String, name: String, kind: String) {
        self.optionID = optionID
        self.name = name
        self.kind = kind
    }
}

public struct ACPPermissionRequest: Equatable, Sendable {
    public let sessionID: String
    public let toolCallID: String
    public let title: String
    public let kind: String
    public let command: String?
    public let filePath: String?
    public let options: [ACPPermissionOption]

    public init(
        sessionID: String,
        toolCallID: String,
        title: String,
        kind: String,
        command: String? = nil,
        filePath: String? = nil,
        options: [ACPPermissionOption] = []
    ) {
        self.sessionID = sessionID
        self.toolCallID = toolCallID
        self.title = title
        self.kind = kind
        self.command = command
        self.filePath = filePath
        self.options = options
    }
}

// MARK: - Parsed Session Updates & Turn Events

public enum ACPSessionUpdate: Equatable, Sendable {
    case agentMessageChunk(text: String, messageID: String?)
    case agentThoughtChunk(text: String)
    case toolCall(ACPToolCallState)
    case plan([ACPPlanEntry])
    case configOptions([ACPConfigOption])
    case modeChanged(String)
    case notice(severity: String, title: String, description: String?)
}

/// Real-time ACP events emitted by `AgentControlPlane` so the SwiftUI chat window can stream
/// assistant replies, thinking summaries, tool calls, and plans directly inline.
public enum ACPTurnEvent: Equatable, Sendable {
    case assistantDelta(String)
    case thoughtDelta(String)
    case toolCallUpdated(ACPToolCallState)
    case planUpdated([ACPPlanEntry])
    case configOptionsUpdated([ACPConfigOption])
    case notice(String)
    case turnCompleted(stopReason: String, finalText: String)
    case turnFailed(String)
}

// MARK: - JSONValue Helpers & ACP Parser (mirroring t3code runtimeModel.ts)

extension JSONValue {
    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return Int(i)
        case .double(let d): return Int(d)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }
}

/// Parses ACP v1 and v2 wire payloads into normalized Swift models (modeled after `t3code`'s
/// `packages/provider-acp/src/server/runtimeModel.ts`).
public enum ACPWireParser {
    public static func parseInitializeResult(_ value: JSONValue) -> ACPInitializeInfo {
        let ver = value["protocolVersion"]?.intValue ?? 1
        let info: ACPAgentInfo? = value["agentInfo"]?.objectValue.map { obj in
            ACPAgentInfo(
                name: obj["name"]?.stringValue ?? "acp-agent",
                title: obj["title"]?.stringValue,
                version: obj["version"]?.stringValue
            )
        }
        let authMethods: [ACPAuthMethod] = (value["authMethods"]?.arrayValue ?? []).compactMap { entry in
            guard let id = entry["id"]?.stringValue, !id.isEmpty else { return nil }
            return ACPAuthMethod(
                id: id,
                name: entry["name"]?.stringValue ?? id,
                type: entry["type"]?.stringValue
            )
        }
        let caps = value["agentCapabilities"]
        let load = caps?["loadSession"]?.boolValue ?? false
        let resume = caps?["sessionCapabilities"]?["resume"] != nil && caps?["sessionCapabilities"]?["resume"] != .null
        return ACPInitializeInfo(
            protocolVersion: ver,
            agentInfo: info,
            authMethods: authMethods,
            supportsLoadSession: load,
            supportsResumeSession: resume
        )
    }

    public static func parseConfigOptions(_ value: JSONValue?) -> [ACPConfigOption] {
        guard let arr = value?.arrayValue else { return [] }
        return arr.compactMap { entry in
            guard let id = entry["id"]?.stringValue, !id.isEmpty else { return nil }
            let name = entry["name"]?.stringValue ?? id
            let category = entry["category"]?.stringValue
            let type = entry["type"]?.stringValue ?? "select"
            let currentValue = entry["currentValue"]?.stringValue ?? ""
            var choices: [ACPSelectChoice] = []
            for opt in entry["options"]?.arrayValue ?? [] {
                if let val = opt["value"]?.stringValue {
                    choices.append(ACPSelectChoice(
                        value: val,
                        name: opt["name"]?.stringValue ?? val,
                        description: opt["description"]?.stringValue
                    ))
                } else if let groupOpts = opt["options"]?.arrayValue {
                    for sub in groupOpts {
                        if let val = sub["value"]?.stringValue {
                            choices.append(ACPSelectChoice(
                                value: val,
                                name: sub["name"]?.stringValue ?? val,
                                description: sub["description"]?.stringValue
                            ))
                        }
                    }
                }
            }
            return ACPConfigOption(
                id: id,
                name: name,
                category: category,
                type: type,
                currentValue: currentValue,
                options: choices
            )
        }
    }

    public static func parseModeState(_ value: JSONValue, configOptions: [ACPConfigOption]) -> ACPModeState? {
        if let modes = value["modes"], let cur = modes["currentModeId"]?.stringValue, !cur.isEmpty {
            let list = (modes["availableModes"]?.arrayValue ?? []).compactMap { m -> ACPModeInfo? in
                guard let id = m["id"]?.stringValue, !id.isEmpty else { return nil }
                return ACPModeInfo(id: id, name: m["name"]?.stringValue ?? id, description: m["description"]?.stringValue)
            }
            if !list.isEmpty { return ACPModeState(currentModeID: cur, availableModes: list) }
        }
        if let modeOpt = configOptions.first(where: { $0.category == "mode" && !$0.options.isEmpty }) {
            let list = modeOpt.options.map { ACPModeInfo(id: $0.value, name: $0.name, description: $0.description) }
            return ACPModeState(currentModeID: modeOpt.currentValue, availableModes: list)
        }
        return nil
    }

    public static func parseSessionSetup(_ value: JSONValue, initialize: ACPInitializeInfo) throws -> ACPSessionSetupInfo {
        guard let sessionID = value["sessionId"]?.stringValue, !sessionID.isEmpty else {
            throw ACPClientError.protocolError("session/new 响应缺少 sessionId")
        }
        let configOptions = parseConfigOptions(value["configOptions"])
        let modes = parseModeState(value, configOptions: configOptions)

        var availableModels: [ACPSelectChoice] = []
        var currentModelID: String?
        if let modelConfig = configOptions.first(where: { $0.category == "model" || $0.id == "model" }) {
            availableModels = modelConfig.options
            currentModelID = modelConfig.currentValue.isEmpty ? nil : modelConfig.currentValue
        } else if let modelsObj = value["models"] {
            currentModelID = modelsObj["currentModelId"]?.stringValue
            availableModels = (modelsObj["availableModels"]?.arrayValue ?? []).compactMap { m in
                guard let id = m["modelId"]?.stringValue ?? m["id"]?.stringValue else { return nil }
                return ACPSelectChoice(
                    value: id,
                    name: m["name"]?.stringValue ?? id,
                    description: m["description"]?.stringValue
                )
            }
        }
        return ACPSessionSetupInfo(
            sessionID: sessionID,
            initialize: initialize,
            configOptions: configOptions,
            modes: modes,
            availableModels: availableModels,
            currentModelID: currentModelID
        )
    }

    public static func parseSessionUpdate(_ params: JSONValue) -> ACPSessionUpdate? {
        guard let upd = params["update"], let kind = upd["sessionUpdate"]?.stringValue else { return nil }
        switch kind {
        case "agent_message_chunk":
            guard let text = extractContentText(upd["content"]), !text.isEmpty else { return nil }
            return .agentMessageChunk(text: text, messageID: upd["messageId"]?.stringValue)

        case "agent_thought_chunk":
            guard let text = extractContentText(upd["content"]), !text.isEmpty else { return nil }
            return .agentThoughtChunk(text: text)

        case "tool_call", "tool_call_update":
            guard let callID = upd["toolCallId"]?.stringValue, !callID.isEmpty else { return nil }
            let defaultStatus: ACPToolCallStatus = (kind == "tool_call") ? .inProgress : .inProgress
            let state = parseToolCall(upd, toolCallID: callID, fallbackStatus: defaultStatus)
            return .toolCall(state)

        case "plan":
            let entries = (upd["entries"]?.arrayValue ?? []).enumerated().map { idx, e in
                ACPPlanEntry(
                    id: "plan-\(idx)",
                    content: e["content"]?.stringValue ?? "Step \(idx + 1)",
                    status: e["status"]?.stringValue ?? "pending"
                )
            }
            return .plan(entries)

        case "plan_update":
            if let planObj = upd["plan"], let rawEntries = planObj["entries"]?.arrayValue {
                let entries = rawEntries.enumerated().map { idx, e in
                    ACPPlanEntry(
                        id: "plan-\(idx)",
                        content: e["content"]?.stringValue ?? "Step \(idx + 1)",
                        status: e["status"]?.stringValue ?? "pending"
                    )
                }
                return .plan(entries)
            }
            return nil

        case "config_option_update":
            return .configOptions(parseConfigOptions(upd["configOptions"]))

        case "current_mode_update":
            if let modeID = upd["currentModeId"]?.stringValue, !modeID.isEmpty {
                return .modeChanged(modeID)
            }
            return nil

        case "notice":
            guard let title = upd["title"]?.stringValue, !title.isEmpty else { return nil }
            return .notice(
                severity: upd["severity"]?.stringValue ?? "info",
                title: title,
                description: upd["description"]?.stringValue
            )

        default:
            return nil
        }
    }

    public static func parsePermissionRequest(_ params: JSONValue) -> ACPPermissionRequest? {
        guard let sessionID = params["sessionId"]?.stringValue,
              let tc = params["toolCall"] else { return nil }
        let callID = tc["toolCallId"]?.stringValue ?? UUID().uuidString
        let title = tc["title"]?.stringValue ?? tc["kind"]?.stringValue ?? "Tool call"
        let kind = tc["kind"]?.stringValue ?? "other"
        let command = extractCommand(rawInput: tc["rawInput"], title: title, kind: kind)
        let paths = extractLocations(tc)
        let options: [ACPPermissionOption] = (params["options"]?.arrayValue ?? []).compactMap { opt in
            guard let id = opt["optionId"]?.stringValue, !id.isEmpty else { return nil }
            return ACPPermissionOption(
                optionID: id,
                name: opt["name"]?.stringValue ?? id,
                kind: opt["kind"]?.stringValue ?? "allow_once"
            )
        }
        return ACPPermissionRequest(
            sessionID: sessionID,
            toolCallID: callID,
            title: title,
            kind: kind,
            command: command,
            filePath: paths.first,
            options: options
        )
    }

    public static func extractContentText(_ content: JSONValue?) -> String? {
        guard let content else { return nil }
        if let s = content.stringValue { return s }
        let type = content["type"]?.stringValue
        switch type {
        case "text":
            return content["text"]?.stringValue
        case "resource":
            if let t = content["resource"]?["text"]?.stringValue { return t }
            if let uri = content["resource"]?["uri"]?.stringValue { return "[resource: \(uri)]" }
            return nil
        case "resource_link":
            let label = content["title"]?.stringValue ?? content["name"]?.stringValue ?? "resource"
            if let uri = content["uri"]?.stringValue { return "\(label): \(uri)" }
            return label
        default:
            return content["text"]?.stringValue
        }
    }

    private static func parseToolCall(
        _ upd: JSONValue,
        toolCallID: String,
        fallbackStatus: ACPToolCallStatus
    ) -> ACPToolCallState {
        let kind = upd["kind"]?.stringValue ?? "other"
        let rawTitle = upd["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let status = normalizeStatus(upd["status"]?.stringValue) ?? fallbackStatus
        var command = extractCommand(rawInput: upd["rawInput"], title: rawTitle, kind: kind)
        let paths = extractLocations(upd)

        let title: String
        var titleDetailFallback: String? = nil
        if let rawTitle, !rawTitle.isEmpty {
            let hasNewline = rawTitle.contains("\n") || rawTitle.contains("\r")
            let matchesCommand = command.map { rawTitle == $0 } ?? false
            let isTooLong = rawTitle.count > 48
            let isShellText = looksLikeShellCommand(rawTitle)
            let looksLikeRawShell = (kind == "execute") && (
                hasNewline || matchesCommand || rawTitle.count > 28 || isShellText
            )
            if hasNewline || matchesCommand || isTooLong || looksLikeRawShell || (kind == "other" && isShellText && rawTitle.contains(" ")) {
                if kind != "other" {
                    title = displayLabel(forKind: kind)
                } else if command != nil || isShellText {
                    title = "Shell"
                } else {
                    title = "Tool"
                }
                if command == nil && (kind == "execute" || title == "Shell") {
                    command = rawTitle
                } else {
                    titleDetailFallback = rawTitle
                }
            } else {
                title = rawTitle
            }
        } else {
            title = kind == "other" ? "other" : displayLabel(forKind: kind)
        }

        var detailParts: [String] = []
        func appendDetail(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if detailParts.contains(trimmed) { return }
            detailParts.append(trimmed)
        }

        if let command, !command.isEmpty {
            appendDetail(command)
        } else if let titleDetailFallback, !titleDetailFallback.isEmpty {
            appendDetail(titleDetailFallback)
        } else if let firstPath = paths.first {
            appendDetail(firstPath)
        }
        if let contentArr = upd["content"]?.arrayValue {
            for item in contentArr {
                if item["type"]?.stringValue == "content", let t = extractContentText(item["content"]), !t.isEmpty {
                    appendDetail(String(t.prefix(600)))
                } else if item["type"]?.stringValue == "diff", let p = item["path"]?.stringValue {
                    appendDetail("diff \(p)")
                }
            }
        }
        if let rawOut = upd["rawOutput"] {
            if let s = rawOut.stringValue, !s.isEmpty {
                appendDetail(String(s.prefix(600)))
            } else if let combined = rawOut["combinedOutput"]?.stringValue ?? rawOut["combined_output"]?.stringValue ?? rawOut["stdout"]?.stringValue, !combined.isEmpty {
                appendDetail(String(combined.prefix(600)))
            }
        }
        let detail = detailParts.joined(separator: "\n")
        return ACPToolCallState(
            toolCallID: toolCallID,
            title: title,
            kind: kind,
            status: status,
            detail: detail,
            command: command,
            filePaths: paths
        )
    }

    private static func displayLabel(forKind kind: String) -> String {
        switch kind.lowercased() {
        case "execute": return "Shell"
        case "read": return "Read"
        case "edit": return "Edit"
        case "delete": return "Delete"
        case "move": return "Move"
        case "search": return "Search"
        case "fetch": return "Fetch"
        case "think": return "Think"
        default: return "Tool"
        }
    }

    private static func looksLikeShellCommand(_ text: String) -> Bool {
        if text.contains("&&") || text.contains("||") || text.contains(" | ") || text.contains(">/") || text.contains("2>&1") || text.contains("$(") || text.contains("; ") {
            return true
        }
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces).lowercased()
        let prefixes = [
            "echo ", "stat ", "ls ", "cat ", "cd ", "git ", "python", "node ", "npm ", "pnpm ",
            "bash ", "sh ", "zsh ", "grep ", "rg ", "find ", "curl ", "wget ", "rm ", "cp ",
            "mv ", "mkdir ", "touch ", "chmod ", "env ", "export ", "set ", "swift ", "xcodebuild "
        ]
        return prefixes.contains { trimmed.hasPrefix($0) }
    }

    private static func normalizeStatus(_ raw: String?) -> ACPToolCallStatus? {
        switch raw {
        case "pending": return .pending
        case "in_progress", "inProgress": return .inProgress
        case "completed": return .completed
        case "failed", "cancelled": return .failed
        default: return nil
        }
    }

    private static func extractCommand(rawInput: JSONValue?, title: String?, kind: String) -> String? {
        if let obj = rawInput?.objectValue {
            for key in ["command", "CommandLine", "command_line", "commandLine", "cmd"] {
                if let s = obj[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    return s
                }
                if let arr = obj[key]?.arrayValue {
                    let parts = arr.compactMap(\.stringValue).filter { !$0.isEmpty }
                    if !parts.isEmpty { return parts.joined(separator: " ") }
                }
            }
        }
        if kind == "execute", let title {
            if let start = title.firstIndex(of: "`"), let end = title[title.index(after: start)...].firstIndex(of: "`") {
                let inner = String(title[title.index(after: start)..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { return inner }
            }
        }
        return nil
    }

    private static func extractLocations(_ upd: JSONValue) -> [String] {
        var paths: [String] = []
        func add(_ s: String?) {
            guard let p = s?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty, !paths.contains(p) else { return }
            paths.append(p)
        }
        for loc in upd["locations"]?.arrayValue ?? [] {
            add(loc["path"]?.stringValue)
        }
        for item in upd["content"]?.arrayValue ?? [] {
            if item["type"]?.stringValue == "diff" { add(item["path"]?.stringValue) }
        }
        if let input = upd["rawInput"]?.objectValue {
            for k in ["path", "filePath", "file_path", "TargetFile", "AbsolutePath"] {
                add(input[k]?.stringValue)
            }
        }
        return paths
    }
}
