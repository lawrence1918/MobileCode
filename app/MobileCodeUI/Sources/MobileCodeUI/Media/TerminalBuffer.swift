import Foundation
import Observation

/// Lightweight line buffer for Channel 0 PTY bytes. Strips ANSI escape sequences and
/// handles CR / BS well enough for CLI log output. (A full VT100 emulator such as SwiftTerm
/// can replace `TerminalMediaView` later without touching the rest of the UI.)
@MainActor
@Observable
public final class TerminalBuffer {
    public private(set) var lines: [String] = [""]
    public private(set) var revision = 0
    public var maxLines = 3000

    private var pendingBytes = Data()

    public init() {}

    public func append(_ data: Data) {
        pendingBytes.append(data)
        // Keep incomplete UTF-8 sequences for the next chunk.
        var text = String(data: pendingBytes, encoding: .utf8)
        var keep = 0
        while text == nil, keep < 4, pendingBytes.count > keep {
            keep += 1
            text = String(data: pendingBytes.dropLast(keep), encoding: .utf8)
        }
        guard let decoded = text else { pendingBytes.removeAll(); return }
        pendingBytes = keep > 0 ? pendingBytes.suffix(keep) : Data()
        ingest(Self.stripANSI(decoded))
    }

    public func append(text: String) { ingest(text) }

    public func clear() {
        lines = [""]
        revision += 1
    }

    public var tail: String { lines.suffix(4).joined(separator: "\n") }

    private func ingest(_ s: String) {
        var current = lines.removeLast()
        var cursorAtStart = false
        for ch in s {
            switch ch {
            case "\n", "\r\n":
                lines.append(current)
                current = ""
                cursorAtStart = false
            case "\r":
                cursorAtStart = true
            case "\u{8}":
                if !current.isEmpty { current.removeLast() }
            default:
                if cursorAtStart { current = ""; cursorAtStart = false }
                current.append(ch)
            }
        }
        lines.append(current)
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        revision += 1
    }

    private static let ansiRegex = try! NSRegularExpression(
        pattern: #"\u001B(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001B]*(?:\u0007|\u001B\\)|[@-Z\\-_])"#
    )

    static func stripANSI(_ s: String) -> String {
        let range = NSRange(s.startIndex..., in: s)
        return ansiRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
    }
}
