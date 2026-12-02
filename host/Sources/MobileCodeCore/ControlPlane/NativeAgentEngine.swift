import Foundation

public enum NativeAPIBackendKind: String, Codable, CaseIterable, Sendable {
    case openRouter
    case deepSeek
    case openAICompatible
    case geminiOpenAI
    case localMLX
}

public struct NativeAgentConfig: Codable, Equatable, Sendable {
    public var backend: NativeAPIBackendKind
    public var endpointURL: URL
    public var apiKey: String
    public var modelID: String
    public var maxIterations: Int
    public var temperature: Double

    public init(
        backend: NativeAPIBackendKind = .openRouter,
        endpointURL: URL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!,
        apiKey: String,
        modelID: String = "deepseek/deepseek-chat",
        maxIterations: Int = 12,
        temperature: Double = 0.2
    ) {
        self.backend = backend
        self.endpointURL = endpointURL
        self.apiKey = apiKey
        self.modelID = modelID
        self.maxIterations = max(1, maxIterations)
        self.temperature = temperature
    }

    public static func deepSeek(apiKey: String, model: String = "deepseek-chat") -> NativeAgentConfig {
        NativeAgentConfig(
            backend: .deepSeek,
            endpointURL: URL(string: "https://api.deepseek.com/v1/chat/completions")!,
            apiKey: apiKey,
            modelID: model
        )
    }

    public static func gemini(apiKey: String, model: String = "gemini-2.5-pro") -> NativeAgentConfig {
        NativeAgentConfig(
            backend: .geminiOpenAI,
            endpointURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")!,
            apiKey: apiKey,
            modelID: model
        )
    }
}

public struct NativeToolCall: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

public struct NativeLLMResponse: Equatable, Sendable {
    public let content: String
    public let toolCalls: [NativeToolCall]

    public init(content: String, toolCalls: [NativeToolCall] = []) {
        self.content = content
        self.toolCalls = toolCalls
    }
}

public struct NativeChatMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: String?
    public let toolCallID: String?
    public let toolCalls: [OpenAIToolCallDTO]?

    enum CodingKeys: String, CodingKey {
        case role, content
        case toolCallID = "tool_call_id"
        case toolCalls = "tool_calls"
    }

    public init(role: String, content: String?, toolCallID: String? = nil, toolCalls: [OpenAIToolCallDTO]? = nil) {
        self.role = role
        self.content = content
        self.toolCallID = toolCallID
        self.toolCalls = toolCalls
    }
}

public struct OpenAIToolCallDTO: Codable, Equatable, Sendable {
    public struct FunctionBody: Codable, Equatable, Sendable {
        public let name: String
        public let arguments: String
        public init(name: String, arguments: String) {
            self.name = name
            self.arguments = arguments
        }
    }
    public let id: String
    public let type: String
    public let function: FunctionBody

    public init(id: String, type: String = "function", function: FunctionBody) {
        self.id = id
        self.type = type
        self.function = function
    }
}

/// Pluggable LLM completion transport — supports remote OpenAI-compatible endpoints (OpenRouter/DeepSeek/Gemini)
/// AND local on-device MLX Swift inference engines via the exact same protocol.
public protocol NativeLLMTransport: Sendable {
    func complete(
        config: NativeAgentConfig,
        messages: [NativeChatMessage],
        tools: [JSONValue]
    ) async throws -> NativeLLMResponse
}

public enum NativeAgentError: Error, Equatable, Sendable {
    case httpError(Int, String)
    case malformedResponse
    case invalidToolArguments(String)
    case maxIterationsReached
}

/// OpenAI-compatible HTTP client (works with OpenRouter, DeepSeek, Gemini OpenAI endpoint, and local Ollama/vLLM).
public struct OpenAICompatibleTransport: NativeLLMTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func complete(
        config: NativeAgentConfig,
        messages: [NativeChatMessage],
        tools: [JSONValue]
    ) async throws -> NativeLLMResponse {
        var req = URLRequest(url: config.endpointURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty {
            req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }
        if config.backend == .openRouter {
            req.setValue("https://mobilecode.local", forHTTPHeaderField: "HTTP-Referer")
            req.setValue("MobileCode iOS", forHTTPHeaderField: "X-Title")
        }

        let body: [String: JSONValue] = [
            "model": .string(config.modelID),
            "temperature": .double(config.temperature),
            "messages": try JSONValue.from(messages),
            "tools": .array(tools),
        ]
        req.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let errText = String(data: data, encoding: .utf8) ?? ""
            throw NativeAgentError.httpError(http.statusCode, errText)
        }

        let decoded = try JSONDecoder().decode(ChatCompletionResponseDTO.self, from: data)
        guard let first = decoded.choices.first else {
            throw NativeAgentError.malformedResponse
        }

        let calls = (first.message.toolCalls ?? []).map {
            NativeToolCall(id: $0.id, name: $0.function.name, argumentsJSON: $0.function.arguments)
        }
        return NativeLLMResponse(content: first.message.content ?? "", toolCalls: calls)
    }

    private struct ChatCompletionResponseDTO: Decodable {
        struct Choice: Decodable {
            struct Msg: Decodable {
                let content: String?
                let toolCalls: [OpenAIToolCallDTO]?
                enum CodingKeys: String, CodingKey {
                    case content
                    case toolCalls = "tool_calls"
                }
            }
            let message: Msg
        }
        let choices: [Choice]
    }
}

public enum NativeAgentEvent: Equatable, Sendable {
    case assistantMessage(String)
    case toolStarted(name: String, summary: String)
    case toolFinished(name: String, outputPreview: String, approved: Bool)
    case completed(finalMessage: String)
}

/// Layer 4 Zero-Container-Overhead Swift Native Agent Fallback Engine:
/// Runs a lightweight agentic tool-use loop directly in Swift on the iOS host (OpenRouter / DeepSeek / Gemini / MLX).
/// - File tools (`read_file`, `write_file`, `list_files`) operate directly on the host Virtio-9P worktree (zero copy).
/// - Shell tool (`run_shell`) dispatches single commands over Virtio-Serial Channel 1 (`exec.run`) directly to
///   Guest PID 1 — NO Node.js / heavy CLI process is spawned inside the Debian VM!
/// - All write/shell actions pass through `ApprovalGateway` first.
public actor NativeAgentEngine {
    private let bus: GuestBusProtocol
    private let approvalGateway: ApprovalGateway
    private let transport: NativeLLMTransport

    public init(
        bus: GuestBusProtocol,
        approvalGateway: ApprovalGateway,
        transport: NativeLLMTransport = OpenAICompatibleTransport()
    ) {
        self.bus = bus
        self.approvalGateway = approvalGateway
        self.transport = transport
    }

    /// Execute one user turn (potentially spanning multiple tool-use iterations) without spawning a guest CLI.
    public func runTurn(
        session: AgentSession,
        userPrompt: String,
        config: NativeAgentConfig,
        onEvent: (@Sendable (NativeAgentEvent) async -> Void)? = nil
    ) async throws -> [CanonicalMessage] {
        var chatMessages: [NativeChatMessage] = [
            NativeChatMessage(
                role: "system",
                content: """
                You are MobileCode Native Agent operating on an iOS-hosted Debian ARM64 workspace.
                Worktree root (host): \(session.worktreePath)
                Worktree root (guest): \(session.guestWorktreePath)
                Git branch: \(session.gitBranch)
                Use read_file, write_file, list_files, and run_shell cleanly and concisely.
                """
            )
        ]

        // Seed from canonical cross-provider transcript so handoffs into Native API keep full history.
        for msg in session.messages.suffix(20) {
            chatMessages.append(NativeChatMessage(role: msg.role.rawValue, content: msg.content))
        }
        chatMessages.append(NativeChatMessage(role: "user", content: userPrompt))

        var generatedMessages: [CanonicalMessage] = [
            CanonicalMessage(role: .user, provider: .nativeAPI, modelID: config.modelID, content: userPrompt)
        ]

        let toolDefs = Self.toolDefinitions()

        for _ in 0..<config.maxIterations {
            let reply = try await transport.complete(
                config: config,
                messages: chatMessages,
                tools: toolDefs
            )

            if !reply.content.isEmpty {
                await onEvent?(.assistantMessage(reply.content))
            }

            if reply.toolCalls.isEmpty {
                let finalMsg = CanonicalMessage(
                    role: .assistant,
                    provider: .nativeAPI,
                    modelID: config.modelID,
                    content: reply.content
                )
                generatedMessages.append(finalMsg)
                await onEvent?(.completed(finalMessage: reply.content))
                return generatedMessages
            }

            let dtoCalls = reply.toolCalls.map {
                OpenAIToolCallDTO(id: $0.id, function: .init(name: $0.name, arguments: $0.argumentsJSON))
            }
            chatMessages.append(NativeChatMessage(
                role: "assistant",
                content: reply.content.isEmpty ? nil : reply.content,
                toolCalls: dtoCalls
            ))

            for call in reply.toolCalls {
                let (output, approved) = await executeTool(call, session: session)
                await onEvent?(.toolFinished(name: call.name, outputPreview: String(output.prefix(200)), approved: approved))

                chatMessages.append(NativeChatMessage(
                    role: "tool",
                    content: output,
                    toolCallID: call.id
                ))
                generatedMessages.append(CanonicalMessage(
                    role: .tool,
                    provider: .nativeAPI,
                    modelID: config.modelID,
                    content: output,
                    toolName: call.name,
                    toolCallID: call.id
                ))
            }
        }

        throw NativeAgentError.maxIterationsReached
    }

    // MARK: - Tool execution (Zero-copy host FS + Channel 1 exec.run)

    private func executeTool(_ call: NativeToolCall, session: AgentSession) async -> (output: String, approved: Bool) {
        guard let argsData = call.argumentsJSON.data(using: .utf8),
              let args = (try? JSONSerialization.jsonObject(with: argsData)) as? [String: Any] else {
            return ("Error: invalid JSON arguments for \(call.name)", false)
        }

        switch call.name {
        case "read_file":
            guard let relPath = args["path"] as? String else {
                return ("Error: missing 'path'", false)
            }
            guard let resolved = safeResolveHostPath(relPath, worktreeHostPath: session.worktreePath) else {
                return ("Error: path escapes worktree boundary", false)
            }
            do {
                let content = try String(contentsOfFile: resolved, encoding: .utf8)
                return (content, true)
            } catch {
                return ("Error reading \(relPath): \(error.localizedDescription)", true)
            }

        case "list_files":
            let rel = (args["path"] as? String) ?? "."
            guard let resolved = safeResolveHostPath(rel, worktreeHostPath: session.worktreePath) else {
                return ("Error: path escapes worktree boundary", false)
            }
            do {
                let items = try FileManager.default.contentsOfDirectory(atPath: resolved).sorted()
                return (items.joined(separator: "\n"), true)
            } catch {
                return ("Error listing \(rel): \(error.localizedDescription)", true)
            }

        case "write_file":
            guard let relPath = args["path"] as? String,
                  let content = args["content"] as? String else {
                return ("Error: missing 'path' or 'content'", false)
            }
            guard let resolved = safeResolveHostPath(relPath, worktreeHostPath: session.worktreePath) else {
                return ("Error: path escapes worktree boundary", false)
            }
            let approval = await approvalGateway.evaluate(ApprovalRequestPayload(
                sessionID: session.id,
                actionType: "file_write",
                filePath: "\(session.guestWorktreePath)/\(relPath)",
                cwd: session.guestWorktreePath
            ))
            guard approval.approved else {
                return ("Action denied by user: \(approval.reason ?? "denied")", false)
            }
            do {
                let url = URL(fileURLWithPath: resolved)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
                return ("Successfully wrote \(content.utf8.count) bytes to \(relPath)", true)
            } catch {
                return ("Error writing \(relPath): \(error.localizedDescription)", true)
            }

        case "run_shell":
            guard let command = args["command"] as? String else {
                return ("Error: missing 'command'", false)
            }
            let approval = await approvalGateway.evaluate(ApprovalRequestPayload(
                sessionID: session.id,
                actionType: "shell_exec",
                command: command,
                cwd: session.guestWorktreePath
            ))
            guard approval.approved else {
                return ("Command denied by user: \(approval.reason ?? "denied")", false)
            }
            do {
                let result: ExecRunResult = try await bus.call(
                    method: ACPMethod.execRun,
                    params: ExecRunParams(
                        command: command,
                        shell: true,
                        cwd: session.guestWorktreePath,
                        timeoutMs: 60_000
                    ),
                    timeoutSeconds: 65
                )
                let summary = """
                exit_code: \(result.exitCode)\(result.timedOut ? " (TIMED OUT)" : "")
                stdout:
                \(result.stdout)
                stderr:
                \(result.stderr)
                """
                return (summary, true)
            } catch {
                return ("Guest exec.run failed: \(error)", true)
            }

        default:
            return ("Error: unknown tool '\(call.name)'", false)
        }
    }

    private func safeResolveHostPath(_ relPath: String, worktreeHostPath: String) -> String? {
        let baseURL = URL(fileURLWithPath: worktreeHostPath).standardizedFileURL
        let targetURL: URL
        if relPath.hasPrefix("/") {
            targetURL = URL(fileURLWithPath: relPath).standardizedFileURL
        } else {
            targetURL = baseURL.appendingPathComponent(relPath).standardizedFileURL
        }
        guard targetURL.path == baseURL.path || targetURL.path.hasPrefix(baseURL.path + "/") else {
            return nil
        }
        return targetURL.path
    }

    private static func toolDefinitions() -> [JSONValue] {
        func tool(name: String, desc: String, props: [String: JSONValue], required: [String]) -> JSONValue {
            .object([
                "type": .string("function"),
                "function": .object([
                    "name": .string(name),
                    "description": .string(desc),
                    "parameters": .object([
                        "type": .string("object"),
                        "properties": .object(props),
                        "required": .array(required.map(JSONValue.string)),
                    ]),
                ]),
            ])
        }

        return [
            tool(
                name: "read_file",
                desc: "Read UTF-8 text content of a file inside the current Git worktree.",
                props: ["path": .object(["type": .string("string")])],
                required: ["path"]
            ),
            tool(
                name: "write_file",
                desc: "Write UTF-8 text content to a file inside the current Git worktree (requires approval).",
                props: [
                    "path": .object(["type": .string("string")]),
                    "content": .object(["type": .string("string")]),
                ],
                required: ["path", "content"]
            ),
            tool(
                name: "list_files",
                desc: "List entries in a directory within the current Git worktree.",
                props: ["path": .object(["type": .string("string")])],
                required: []
            ),
            tool(
                name: "run_shell",
                desc: "Execute a single shell command inside the Debian ARM64 sandbox via Virtio-Serial Channel 1 without launching Node.js.",
                props: ["command": .object(["type": .string("string")])],
                required: ["command"]
            ),
        ]
    }
}
