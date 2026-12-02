import Foundation

/// Append-only, size-capped text log kept next to `console.log` so device logs can be pulled with
/// `devicectl device copy from … "Library/Application Support/vm/harness.log"`.
///
/// Records PTY output (ANSI escapes stripped) and harness lifecycle events. When the file exceeds
/// `maxBytes` it is rotated to `<name>.1`.
public actor DiagnosticLog {
    private let url: URL
    private let maxBytes: Int
    private var handle: FileHandle?
    private var written = 0
    private var pendingLine = ""
    private let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withTime, .withColonSeparatorInTime, .withFractionalSeconds]
        return f
    }()

    public init(url: URL, maxBytes: Int = 2 * 1024 * 1024) {
        self.url = url
        self.maxBytes = maxBytes
    }

    public func note(_ message: String) {
        write("[\(stamp.string(from: Date()))] \(message)\n")
    }

    /// Raw PTY bytes → ANSI-stripped lines, each prefixed with a timestamp.
    public func pty(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return }
        pendingLine += OAuthInterceptor.stripANSIEscapes(text)
        var lines = pendingLine.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
        pendingLine = lines.popLast() ?? ""
        if pendingLine.count > 4096 {
            lines.append(pendingLine)
            pendingLine = ""
        }
        let ts = stamp.string(from: Date())
        var out = ""
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            out += "[\(ts)] | \(trimmed)\n"
        }
        if !out.isEmpty { write(out) }
    }

    private func write(_ s: String) {
        let data = Data(s.utf8)
        if handle == nil { open() }
        if written + data.count > maxBytes { rotate() }
        handle?.write(data)
        written += data.count
    }

    private func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let old = url.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
        open()
    }
}
