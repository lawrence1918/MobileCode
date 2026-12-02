import Foundation

public struct DetectedOAuthFlow: Equatable, Sendable {
    public let authorizationURL: URL
    public let callbackPort: UInt16
    public let callbackScheme: String
    public let providerHint: String

    public init(
        authorizationURL: URL,
        callbackPort: UInt16,
        callbackScheme: String = "http",
        providerHint: String
    ) {
        self.authorizationURL = authorizationURL
        self.callbackPort = callbackPort
        self.callbackScheme = callbackScheme
        self.providerHint = providerHint
    }
}

/// Abstraction over iOS `ASWebAuthenticationSession` so Layer 3 stays decoupled from UIKit/SwiftUI windows.
public protocol WebAuthenticationPresenter: Sendable {
    /// Launches `ASWebAuthenticationSession` for `url` and returns the captured callback URL.
    func authenticate(url: URL, callbackScheme: String?) async throws -> URL
}

public protocol OAuthCallbackHTTPForwarder: Sendable {
    /// Forwards the captured OAuth redirect query/path to `http://127.0.0.1:<hostPort><path>?<query>`.
    func forwardCallback(to localURL: URL) async throws -> Int
}

public struct URLSessionOAuthForwarder: OAuthCallbackHTTPForwarder {
    public init() {}

    public func forwardCallback(to localURL: URL) async throws -> Int {
        var req = URLRequest(url: localURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        let (_, response) = try await URLSession.shared.data(for: req)
        return (response as? HTTPURLResponse)?.statusCode ?? 200
    }
}

public enum OAuthBridgeError: Error, Equatable, Sendable {
    case noPresenterConfigured
    case failedToRewriteCallbackURL
    case callbackHTTPFailed(Int)
}

/// Real-time PTY stream scanner and OAuth callback bridge:
/// 1. Strips ANSI CSI escape sequences & buffers partial chunks across PTY reads.
/// 2. Detects OAuth login URLs printed by Claude Code, Codex, OpenCode, or generic localhost-callback CLIs.
/// 3. Automatically ensures a Slirp `hostfwd` rule exists for the callback port.
/// 4. Invokes host `ASWebAuthenticationSession` via `WebAuthenticationPresenter`.
/// 5. Forwards the OAuth callback request into QEMU's forwarded loopback port so the guest CLI finishes login.
public actor OAuthInterceptor {
    private var lineBuffer = ""
    private var recentlyHandledURLs: [String: Date] = [:]
    private let dedupWindowSeconds: TimeInterval = 30

    private let portForwarder: SlirpPortForwarder
    private let httpForwarder: OAuthCallbackHTTPForwarder
    private var presenter: WebAuthenticationPresenter?
    private var eventContinuations: [UUID: AsyncStream<DetectedOAuthFlow>.Continuation] = [:]

    public init(
        portForwarder: SlirpPortForwarder,
        httpForwarder: OAuthCallbackHTTPForwarder = URLSessionOAuthForwarder(),
        presenter: WebAuthenticationPresenter? = nil
    ) {
        self.portForwarder = portForwarder
        self.httpForwarder = httpForwarder
        self.presenter = presenter
    }

    public func setPresenter(_ presenter: WebAuthenticationPresenter?) {
        self.presenter = presenter
    }

    public func detectedFlowStream() -> AsyncStream<DetectedOAuthFlow> {
        let id = UUID()
        return AsyncStream { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id: id) }
            }
        }
    }

    /// Feed raw PTY output bytes from Channel 0. Returns newly detected OAuth flows (if any).
    public func ingestPTYChunk(_ data: Data) -> [DetectedOAuthFlow] {
        guard let rawText = String(data: data, encoding: .utf8) else { return [] }
        let cleaned = Self.stripANSIEscapes(rawText)
        lineBuffer.append(cleaned)

        // Keep lineBuffer bounded to prevent unbounded growth during massive build logs.
        if lineBuffer.count > 16_384 {
            lineBuffer = String(lineBuffer.suffix(8_192))
        }

        // Only parse complete lines (terminated by \n or \r) or whitespace-delimited URLs;
        // retain the trailing partial line in buffer so URLs split across chunks are captured intact.
        var detected: [DetectedOAuthFlow] = []
        let lines = lineBuffer.components(separatedBy: CharacterSet.newlines)
        guard lines.count > 1 else {
            return []
        }

        let completeLines = lines.dropLast()
        lineBuffer = lines.last ?? ""

        let now = Date()
        recentlyHandledURLs = recentlyHandledURLs.filter { now.timeIntervalSince($0.value) < dedupWindowSeconds }

        for line in completeLines {
            for flow in Self.extractOAuthFlows(from: line) {
                let key = flow.authorizationURL.absoluteString
                if recentlyHandledURLs[key] == nil {
                    recentlyHandledURLs[key] = now
                    detected.append(flow)
                    for cont in eventContinuations.values {
                        cont.yield(flow)
                    }
                }
            }
        }
        return detected
    }

    /// Execute the full end-to-end OAuth bridge for a detected flow:
    /// forward guest callback port -> open native auth session -> deliver callback to guest CLI.
    public func performOAuthBridge(for flow: DetectedOAuthFlow) async throws {
        guard let presenter else {
            throw OAuthBridgeError.noPresenterConfigured
        }

        let rule = try await portForwarder.forward(
            guestPort: flow.callbackPort,
            preferredHostPort: flow.callbackPort,
            purpose: .oauthCallback
        )
        defer {
            Task { await self.portForwarder.remove(guestPort: flow.callbackPort) }
        }

        let callbackURL = try await presenter.authenticate(
            url: flow.authorizationURL,
            callbackScheme: flow.callbackScheme
        )

        guard var comps = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw OAuthBridgeError.failedToRewriteCallbackURL
        }
        comps.scheme = "http"
        comps.host = rule.bindAddress
        comps.port = Int(rule.hostPort)

        guard let targetURL = comps.url else {
            throw OAuthBridgeError.failedToRewriteCallbackURL
        }

        let statusCode = try await httpForwarder.forwardCallback(to: targetURL)
        guard (200..<400).contains(statusCode) else {
            throw OAuthBridgeError.callbackHTTPFailed(statusCode)
        }
    }

    // MARK: - Pure parsing helpers (publicly testable)

    public nonisolated static func stripANSIEscapes(_ input: String) -> String {
        // Remove CSI sequences (\u{1B}[...m/K/H) and OSC sequences (\u{1B}]...\u{07})
        let pattern = #"\x1B\[[0-9;?]*[ -/]*[@-~]|\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: "")
    }

    public nonisolated static func extractOAuthFlows(from text: String) -> [DetectedOAuthFlow] {
        let urlPattern = #"https://[^\s"'<>)\]]+"#
        guard let regex = try? NSRegularExpression(pattern: urlPattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, range: range)

        var results: [DetectedOAuthFlow] = []
        for match in matches {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            var candidate = String(text[swiftRange])
            // Trim trailing punctuation commonly printed after URLs
            while let last = candidate.last, [".", ",", ";", ":"].contains(last) {
                candidate.removeLast()
            }
            guard let url = URL(string: candidate),
                  let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                continue
            }

            if let port = extractLocalhostCallbackPort(from: comps) {
                let host = (url.host ?? "").lowercased()
                let provider = inferProvider(host: host)
                results.append(DetectedOAuthFlow(
                    authorizationURL: url,
                    callbackPort: port,
                    callbackScheme: "http",
                    providerHint: provider
                ))
            }
        }
        return results
    }

    private nonisolated static func extractLocalhostCallbackPort(from comps: URLComponents) -> UInt16? {
        guard let items = comps.queryItems else { return nil }
        for item in items where ["redirect_uri", "callback", "return_to"].contains(item.name.lowercased()) {
            guard let raw = item.value,
                  let decoded = raw.removingPercentEncoding ?? Optional(raw),
                  let cbURL = URL(string: decoded),
                  let host = cbURL.host?.lowercased(),
                  ["localhost", "127.0.0.1", "[::1]"].contains(host),
                  let port = cbURL.port,
                  port > 0 && port <= Int(UInt16.max) else {
                continue
            }
            return UInt16(port)
        }
        return nil
    }

    private nonisolated static func inferProvider(host: String) -> String {
        if host.contains("anthropic") || host.contains("claude") { return "anthropic" }
        if host.contains("openai") || host.contains("chatgpt") { return "openai" }
        if host.contains("google") || host.contains("gemini") { return "google" }
        if host.contains("github") { return "github" }
        return host
    }

    private func removeSubscriber(id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }
}
