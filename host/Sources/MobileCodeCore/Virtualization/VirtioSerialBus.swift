import Foundation

/// Abstraction over Layer 2 Virtio-Serial Dual-Channel communication bus so Layer 4 services
/// can communicate cleanly with either a real QEMU VM or an in-memory test double.
public protocol GuestBusProtocol: Sendable {
    /// Raw PTY output stream from Channel 0 (`/dev/vport0p1`).
    func ptyOutputStream() async -> AsyncStream<Data>

    /// Write raw terminal user input bytes to Channel 0.
    func writePTYInput(_ data: Data) async throws

    /// Send a JSON-RPC 2.0 request over Channel 1 (`/dev/vport0p2`) and await its typed result.
    func call<Params: Encodable, Result: Decodable>(
        method: String,
        params: Params?,
        timeoutSeconds: TimeInterval
    ) async throws -> Result

    /// Stream of unsolicited JSON-RPC notifications emitted by Guest PID 1 (`guest.ready`, `guest.telemetry`, `process.exited`, `network.ports_changed`).
    func notificationStream() async -> AsyncStream<RPCMessage>

    /// Register handler for Guest -> Host RPC requests (specifically `approval.request`).
    func setInboundRequestHandler(
        _ handler: @escaping @Sendable (RPCMessage) async -> RPCMessage
    ) async
}

public extension GuestBusProtocol {
    func call<Params: Encodable, Result: Decodable>(
        method: String,
        params: Params?
    ) async throws -> Result {
        try await call(method: method, params: params, timeoutSeconds: 30)
    }
}

public enum VirtioSerialError: Error, Equatable, Sendable, LocalizedError {
    case notConnected
    case writeFailed(Int32)
    case timeout(String)
    case remoteError(RPCErrorPayload)
    case invalidResponse
    case busClosed

    public var errorDescription: String? {
        switch self {
        case .notConnected: return "虚拟机通道未连接"
        case .writeFailed(let code): return "写入虚拟机通道失败 (errno \(code))"
        case .timeout(let method): return "虚拟机 RPC 超时：\(method)"
        case .remoteError(let err): return "\(err.message) (code \(err.code))"
        case .invalidResponse: return "虚拟机返回了无效响应"
        case .busClosed: return "虚拟机通道已关闭"
        }
    }
}

/// Concrete POSIX-FD backed dual-channel Virtio-Serial bus connected to `CQEMUBridge` socketpairs.
public actor VirtioSerialBus: GuestBusProtocol {
    private var ch0FD: Int32 = -1
    private var ch1FD: Int32 = -1
    private var isRunning = false

    private var ch0Continuations: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var notificationContinuations: [UUID: AsyncStream<RPCMessage>.Continuation] = [:]
    private var pendingRequests: [String: CheckedContinuation<RPCMessage, Error>] = [:]
    private var inboundHandler: (@Sendable (RPCMessage) async -> RPCMessage)?

    private var requestCounter: UInt64 = 0
    /// Guest session currently attached to Channel 0 (tracked from spawn / switch / exit traffic).
    public private(set) var activePTYSessionID: String?
    /// Size of the host terminal emulator; applied to newly attached PTYs and on resize.
    private var terminalSize: (rows: UInt16, cols: UInt16)?
    private var ch0ReadTask: Task<Void, Never>?
    private var ch1ReadTask: Task<Void, Never>?

    public init() {}

    /// Attach host-side socketpair FDs returned by `mc_qemu_start` and begin background read loops.
    public func attach(ch0HostFD: Int32, ch1HostFD: Int32) {
        detach()
        self.ch0FD = ch0HostFD
        self.ch1FD = ch1HostFD
        self.isRunning = true

        if ch0HostFD >= 0 {
            let fd0 = ch0HostFD
            ch0ReadTask = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.readChannel0Loop(fd: fd0)
            }
        }
        if ch1HostFD >= 0 {
            let fd1 = ch1HostFD
            ch1ReadTask = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.readChannel1Loop(fd: fd1)
            }
        }
    }

    public func detach() {
        isRunning = false
        ch0ReadTask?.cancel()
        ch1ReadTask?.cancel()
        ch0ReadTask = nil
        ch1ReadTask = nil
        ch0FD = -1
        ch1FD = -1

        for (_, cont) in pendingRequests {
            cont.resume(throwing: VirtioSerialError.busClosed)
        }
        pendingRequests.removeAll()
    }

    public func ptyOutputStream() -> AsyncStream<Data> {
        let id = UUID()
        return AsyncStream { continuation in
            ch0Continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeCh0Subscriber(id: id) }
            }
        }
    }

    public func notificationStream() -> AsyncStream<RPCMessage> {
        let id = UUID()
        return AsyncStream { continuation in
            notificationContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeNotificationSubscriber(id: id) }
            }
        }
    }

    public func setInboundRequestHandler(
        _ handler: @escaping @Sendable (RPCMessage) async -> RPCMessage
    ) {
        self.inboundHandler = handler
    }

    public func writePTYInput(_ data: Data) async throws {
        guard isRunning, ch0FD >= 0 else {
            throw VirtioSerialError.notConnected
        }
        try writeAll(fd: ch0FD, data: data)
    }

    public func call<Params: Encodable, Result: Decodable>(
        method: String,
        params: Params?,
        timeoutSeconds: TimeInterval
    ) async throws -> Result {
        guard isRunning, ch1FD >= 0 else {
            throw VirtioSerialError.notConnected
        }

        requestCounter &+= 1
        let reqID = "h-\(requestCounter)"
        var encodedParams = try params.map { try JSONValue.from($0) }
        var attachedSession: String?
        if case .object(var obj)? = encodedParams, case .string(let sid)? = obj["session_id"] {
            if method == ACPMethod.processSpawn, obj["attach_pty"] != .bool(false) {
                attachedSession = sid
                if let size = terminalSize, Self.followsTerminalSize(sid) {
                    obj["rows"] = .int(Int64(size.rows))
                    obj["cols"] = .int(Int64(size.cols))
                    encodedParams = .object(obj)
                }
            } else if method == ACPMethod.processSwitchPTY {
                attachedSession = sid
            }
        }
        let msg = RPCMessage(id: reqID, method: method, params: encodedParams)
        let frame = try Channel1FrameCodec.encode(msg)

        let response: RPCMessage = try await withCheckedThrowingContinuation { continuation in
            pendingRequests[reqID] = continuation
            do {
                try writeAll(fd: ch1FD, data: frame)
            } catch {
                pendingRequests.removeValue(forKey: reqID)
                continuation.resume(throwing: error)
                return
            }

            if timeoutSeconds > 0 {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    await self?.timeoutRequest(id: reqID, method: method)
                }
            }
        }

        if let rpcError = response.error {
            throw VirtioSerialError.remoteError(rpcError)
        }
        guard let resultVal = response.result else {
            throw VirtioSerialError.invalidResponse
        }
        if let attachedSession {
            activePTYSessionID = attachedSession
            if method == ACPMethod.processSwitchPTY { sendResizeForActivePTY() }
        }
        return try resultVal.decode(Result.self)
    }

    /// Login PTYs stay wide (200 cols) so CLIs never hard-wrap the auth URL we scan for.
    nonisolated static func followsTerminalSize(_ sessionID: String) -> Bool {
        !sessionID.hasPrefix("mc-login-")
    }

    /// Record the host terminal emulator's grid size and resize the attached guest PTY to match.
    public func setTerminalSize(rows: UInt16, cols: UInt16) {
        guard rows > 0, cols > 0 else { return }
        if let cur = terminalSize, cur.rows == rows, cur.cols == cols { return }
        terminalSize = (rows, cols)
        sendResizeForActivePTY()
    }

    private func sendResizeForActivePTY() {
        guard let sid = activePTYSessionID, let size = terminalSize, Self.followsTerminalSize(sid) else { return }
        Task { [weak self] in
            let _: JSONValue? = try? await self?.call(
                method: ACPMethod.processResizePTY,
                params: ProcessResizeParams(sessionID: sid, rows: size.rows, cols: size.cols),
                timeoutSeconds: 5)
        }
    }

    // MARK: - Internal loops

    private func removeCh0Subscriber(id: UUID) {
        ch0Continuations.removeValue(forKey: id)
    }

    private func removeNotificationSubscriber(id: UUID) {
        notificationContinuations.removeValue(forKey: id)
    }

    private func timeoutRequest(id: String, method: String) {
        if let cont = pendingRequests.removeValue(forKey: id) {
            cont.resume(throwing: VirtioSerialError.timeout(method))
        }
    }

    private func broadcastPTY(_ data: Data) {
        for cont in ch0Continuations.values {
            cont.yield(data)
        }
    }

    private func handleChannel1Message(_ msg: RPCMessage) async {
        if msg.isResponse, let id = msg.id {
            if let cont = pendingRequests.removeValue(forKey: id) {
                cont.resume(returning: msg)
            }
            return
        }

        if msg.isNotification {
            if msg.method == ACPMethod.processExited, case .object(let o)? = msg.params,
               case .string(let sid)? = o["session_id"], sid == activePTYSessionID {
                activePTYSessionID = nil
            }
            for cont in notificationContinuations.values {
                cont.yield(msg)
            }
            return
        }

        if msg.isRequest, let id = msg.id {
            let reply: RPCMessage
            if let handler = inboundHandler {
                reply = await handler(msg)
            } else {
                reply = RPCMessage(
                    id: id,
                    error: RPCErrorPayload(
                        code: ACPErrorCode.methodNotFound.rawValue,
                        message: "No host handler registered for \(msg.method ?? "unknown")"
                    )
                )
            }
            if let frame = try? Channel1FrameCodec.encode(reply), ch1FD >= 0 {
                try? writeAll(fd: ch1FD, data: frame)
            }
        }
    }

    private nonisolated func readChannel0Loop(fd: Int32) async {
        var buf = [UInt8](repeating: 0, count: 4096)
        while !Task.isCancelled {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                let data = Data(bytes: buf, count: n)
                await broadcastPTY(data)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    private nonisolated func readChannel1Loop(fd: Int32) async {
        var buf = [UInt8](repeating: 0, count: 8192)
        var codec = Channel1FrameCodec()
        while !Task.isCancelled {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                let chunk = Data(bytes: buf, count: n)
                if let messages = try? codec.feed(chunk) {
                    for msg in messages {
                        await handleChannel1Message(msg)
                    }
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    private nonisolated func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = write(fd, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    throw VirtioSerialError.writeFailed(errno)
                }
            }
        }
    }
}
