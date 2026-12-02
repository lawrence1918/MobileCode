import Foundation

/// Protocol version matching `guest/pid1/internal/agent/daemon.go`.
public enum ACPConstants {
    public static let jsonRPCVersion = "2.0"
    public static let protocolVersion = "1.0.0"
    public static let maxFrameSize = 4 * 1024 * 1024
}

/// Method names for Virtio-Serial Channel 1 (`/dev/vport0p2`) JSON-RPC 2.0 / ACP control bus.
public enum ACPMethod {
    // Guest -> Host notifications
    public static let guestReady = "guest.ready"
    public static let guestTelemetry = "guest.telemetry"
    public static let processExited = "process.exited"
    public static let networkPortsChanged = "network.ports_changed"
    public static let guestOpenURL = "guest.open_url"

    // Guest -> Host requests (expects response)
    public static let approvalRequest = "approval.request"

    // Host -> Guest requests (expects response)
    public static let guestPing = "guest.ping"
    public static let guestShutdown = "guest.shutdown"
    public static let processSpawn = "process.spawn"
    public static let processFreeze = "process.freeze"
    public static let processResume = "process.resume"
    public static let processKill = "process.kill"
    public static let processList = "process.list"
    public static let processResizePTY = "process.resize_pty"
    public static let processSwitchPTY = "process.switch_pty"
    public static let execRun = "exec.run"
    public static let execCancel = "exec.cancel"
    public static let telemetryGet = "telemetry.get"
    public static let networkGetPorts = "network.get_ports"
}

/// Standard JSON-RPC 2.0 and ACP domain error codes.
public enum ACPErrorCode: Int, Sendable {
    case parseError = -32700
    case invalidRequest = -32600
    case methodNotFound = -32601
    case invalidParams = -32602
    case internalError = -32603

    case processNotFound = -32001
    case spawnFailed = -32002
    case approvalDenied = -32003
    case approvalTimeout = -32004
    case execTimeout = -32005
    case resourceLimit = -32006
}

/// Type-erased JSON value for dynamic JSON-RPC 2.0 params/results.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let a):
            try container.encode(a)
        case .object(let o):
            try container.encode(o)
        }
    }

    /// Encode any `Encodable` into a `JSONValue`.
    public static func from<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Decode this `JSONValue` into a strongly typed `Decodable`.
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let data = try JSONEncoder().encode(self)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

public struct RPCErrorPayload: Codable, Error, Equatable, Sendable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct RPCMessage: Codable, Equatable, Sendable {
    public let jsonrpc: String
    public let id: String?
    public let method: String?
    public let params: JSONValue?
    public let result: JSONValue?
    public let error: RPCErrorPayload?

    public init(
        jsonrpc: String = ACPConstants.jsonRPCVersion,
        id: String? = nil,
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

// MARK: - Typed ACP Payloads

public struct GuestReadyPayload: Codable, Equatable, Sendable {
    public let bootDurationMs: Int64
    public let kernelRelease: String
    public let memTotalKB: UInt64
    public let zramSizeKB: UInt64
    public let workspacePath: String
    public let workspaceReady: Bool
    public let protocolVersion: String

    enum CodingKeys: String, CodingKey {
        case bootDurationMs = "boot_duration_ms"
        case kernelRelease = "kernel_release"
        case memTotalKB = "mem_total_kb"
        case zramSizeKB = "zram_size_kb"
        case workspacePath = "workspace_path"
        case workspaceReady = "workspace_ready"
        case protocolVersion = "protocol_version"
    }

    public init(
        bootDurationMs: Int64,
        kernelRelease: String,
        memTotalKB: UInt64,
        zramSizeKB: UInt64,
        workspacePath: String,
        workspaceReady: Bool,
        protocolVersion: String = ACPConstants.protocolVersion
    ) {
        self.bootDurationMs = bootDurationMs
        self.kernelRelease = kernelRelease
        self.memTotalKB = memTotalKB
        self.zramSizeKB = zramSizeKB
        self.workspacePath = workspacePath
        self.workspaceReady = workspaceReady
        self.protocolVersion = protocolVersion
    }
}

public struct ProcessSpawnParams: Codable, Equatable, Sendable {
    public let sessionID: String
    public let harness: String
    public let command: String
    public let args: [String]
    public let cwd: String
    public let env: [String: String]
    public let rows: UInt16
    public let cols: UInt16
    public let attachPTY: Bool

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case harness, command, args, cwd, env, rows, cols
        case attachPTY = "attach_pty"
    }

    public init(
        sessionID: String,
        harness: String,
        command: String,
        args: [String] = [],
        cwd: String = "/workspace",
        env: [String: String] = [:],
        rows: UInt16 = 32,
        cols: UInt16 = 100,
        attachPTY: Bool = true
    ) {
        self.sessionID = sessionID
        self.harness = harness
        self.command = command
        self.args = args
        self.cwd = cwd
        self.env = env
        self.rows = rows
        self.cols = cols
        self.attachPTY = attachPTY
    }
}

public struct ProcessSpawnResult: Codable, Equatable, Sendable {
    public let sessionID: String
    public let pid: Int
    public let state: String

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case pid, state
    }

    public init(sessionID: String, pid: Int, state: String) {
        self.sessionID = sessionID
        self.pid = pid
        self.state = state
    }
}

public struct ProcessControlParams: Codable, Equatable, Sendable {
    public let sessionID: String
    public let signal: String?

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case signal
    }

    public init(sessionID: String, signal: String? = nil) {
        self.sessionID = sessionID
        self.signal = signal
    }
}

public struct ProcessResizeParams: Codable, Equatable, Sendable {
    public let sessionID: String
    public let rows: UInt16
    public let cols: UInt16

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case rows, cols
    }

    public init(sessionID: String, rows: UInt16, cols: UInt16) {
        self.sessionID = sessionID
        self.rows = rows
        self.cols = cols
    }
}

public struct ProcessInfoPayload: Codable, Equatable, Sendable {
    public let sessionID: String
    public let harness: String
    public let pid: Int
    public let state: String
    public let rssKB: UInt64
    public let cwd: String
    public let startedAt: Int64

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case harness, pid, state
        case rssKB = "rss_kb"
        case cwd
        case startedAt = "started_at"
    }

    public init(sessionID: String, harness: String, pid: Int, state: String, rssKB: UInt64, cwd: String, startedAt: Int64) {
        self.sessionID = sessionID
        self.harness = harness
        self.pid = pid
        self.state = state
        self.rssKB = rssKB
        self.cwd = cwd
        self.startedAt = startedAt
    }
}

/// `guest.open_url`: a guest process called `$BROWSER` / `xdg-open` (PID 1's browser shim).
public struct GuestOpenURLPayload: Codable, Equatable, Sendable {
    public let sessionID: String?
    public let url: String

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case url
    }

    public init(sessionID: String?, url: String) {
        self.sessionID = sessionID
        self.url = url
    }
}

public struct ProcessExitedPayload: Codable, Equatable, Sendable {
    public let sessionID: String
    public let pid: Int
    public let exitCode: Int
    public let signal: String?

    public init(sessionID: String, pid: Int, exitCode: Int, signal: String? = nil) {
        self.sessionID = sessionID
        self.pid = pid
        self.exitCode = exitCode
        self.signal = signal
    }

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case pid
        case exitCode = "exit_code"
        case signal
    }
}

public struct ExecRunParams: Codable, Equatable, Sendable {
    public let execID: String
    public let command: String
    public let args: [String]
    public let shell: Bool
    public let cwd: String
    public let env: [String: String]
    public let timeoutMs: Int64

    enum CodingKeys: String, CodingKey {
        case execID = "exec_id"
        case command, args, shell, cwd, env
        case timeoutMs = "timeout_ms"
    }

    public init(
        execID: String = UUID().uuidString,
        command: String,
        args: [String] = [],
        shell: Bool = true,
        cwd: String = "/workspace",
        env: [String: String] = [:],
        timeoutMs: Int64 = 60_000
    ) {
        self.execID = execID
        self.command = command
        self.args = args
        self.shell = shell
        self.cwd = cwd
        self.env = env
        self.timeoutMs = timeoutMs
    }
}

public struct ExecRunResult: Codable, Equatable, Sendable {
    public let execID: String
    public let exitCode: Int
    public let stdout: String
    public let stderr: String
    public let durationMs: Int64
    public let timedOut: Bool

    enum CodingKeys: String, CodingKey {
        case execID = "exec_id"
        case exitCode = "exit_code"
        case stdout, stderr
        case durationMs = "duration_ms"
        case timedOut = "timed_out"
    }

    public init(execID: String, exitCode: Int, stdout: String, stderr: String, durationMs: Int64, timedOut: Bool) {
        self.execID = execID
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.durationMs = durationMs
        self.timedOut = timedOut
    }
}

public struct GuestTelemetrySnapshot: Codable, Equatable, Sendable {
    public let timestampUnix: Int64
    public let memTotalKB: UInt64
    public let memAvailKB: UInt64
    public let memUsedKB: UInt64
    public let zramTotalKB: UInt64
    public let zramUsedKB: UInt64
    public let zramCompKB: UInt64
    public let load1: Double
    public let processes: [ProcessInfoPayload]

    enum CodingKeys: String, CodingKey {
        case timestampUnix = "timestamp_unix"
        case memTotalKB = "mem_total_kb"
        case memAvailKB = "mem_avail_kb"
        case memUsedKB = "mem_used_kb"
        case zramTotalKB = "zram_total_kb"
        case zramUsedKB = "zram_used_kb"
        case zramCompKB = "zram_comp_kb"
        case load1 = "load_1"
        case processes
    }

    public init(
        timestampUnix: Int64,
        memTotalKB: UInt64,
        memAvailKB: UInt64,
        memUsedKB: UInt64,
        zramTotalKB: UInt64,
        zramUsedKB: UInt64,
        zramCompKB: UInt64,
        load1: Double,
        processes: [ProcessInfoPayload]
    ) {
        self.timestampUnix = timestampUnix
        self.memTotalKB = memTotalKB
        self.memAvailKB = memAvailKB
        self.memUsedKB = memUsedKB
        self.zramTotalKB = zramTotalKB
        self.zramUsedKB = zramUsedKB
        self.zramCompKB = zramCompKB
        self.load1 = load1
        self.processes = processes
    }
}

public struct ListeningPort: Codable, Equatable, Hashable, Sendable {
    public let port: UInt16
    public let address: String
    public let `protocol`: String

    public init(port: UInt16, address: String, protocol proto: String = "tcp") {
        self.port = port
        self.address = address
        self.`protocol` = proto
    }
}

public struct NetworkPortsPayload: Codable, Equatable, Sendable {
    public let ports: [ListeningPort]

    public init(ports: [ListeningPort]) {
        self.ports = ports
    }
}

public struct ApprovalRequestPayload: Codable, Equatable, Sendable {
    public let requestID: String
    public let sessionID: String
    public let actionType: String
    public let command: String?
    public let filePath: String?
    public let cwd: String?
    public let metadata: [String: String]?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case sessionID = "session_id"
        case actionType = "action_type"
        case command
        case filePath = "file_path"
        case cwd, metadata
    }

    public init(
        requestID: String = UUID().uuidString,
        sessionID: String,
        actionType: String,
        command: String? = nil,
        filePath: String? = nil,
        cwd: String? = nil,
        metadata: [String: String]? = nil
    ) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.actionType = actionType
        self.command = command
        self.filePath = filePath
        self.cwd = cwd
        self.metadata = metadata
    }
}

public struct ApprovalDecisionPayload: Codable, Equatable, Sendable {
    public let requestID: String
    public let approved: Bool
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case approved, reason
    }

    public init(requestID: String, approved: Bool, reason: String? = nil) {
        self.requestID = requestID
        self.approved = approved
        self.reason = reason
    }
}

// MARK: - Length-Prefixed Wire Framing Codec (4-byte Big-Endian uint32 + UTF-8 JSON)

public enum FrameCodecError: Error, Equatable, Sendable {
    case frameTooLarge(Int)
    case invalidFrameLength(UInt32)
}

public struct Channel1FrameCodec {
    private var buffer = Data()

    public init() {}

    /// Encode an `RPCMessage` into a length-prefixed wire frame.
    public static func encode(_ message: RPCMessage) throws -> Data {
        let payload = try JSONEncoder().encode(message)
        guard payload.count <= ACPConstants.maxFrameSize else {
            throw FrameCodecError.frameTooLarge(payload.count)
        }
        var lengthBE = UInt32(payload.count).bigEndian
        var frame = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    /// Feed raw bytes received from Channel 1 and extract all complete decoded `RPCMessage`s.
    public mutating func feed(_ chunk: Data) throws -> [RPCMessage] {
        buffer.append(chunk)
        var messages: [RPCMessage] = []
        let decoder = JSONDecoder()

        while buffer.count >= 4 {
            let length: UInt32 = buffer.prefix(4).withUnsafeBytes { raw in
                let b0 = UInt32(raw[0]) << 24
                let b1 = UInt32(raw[1]) << 16
                let b2 = UInt32(raw[2]) << 8
                let b3 = UInt32(raw[3])
                return b0 | b1 | b2 | b3
            }

            guard length > 0 && Int(length) <= ACPConstants.maxFrameSize else {
                buffer.removeAll(keepingCapacity: false)
                throw FrameCodecError.invalidFrameLength(length)
            }

            let totalLen = 4 + Int(length)
            guard buffer.count >= totalLen else {
                break // Wait for more bytes
            }

            let payload = buffer.subdata(in: 4..<totalLen)
            buffer.removeSubrange(0..<totalLen)

            let msg = try decoder.decode(RPCMessage.self, from: payload)
            messages.append(msg)
        }
        return messages
    }
}
