import Foundation

/// On-disk snapshot of control-plane sessions so conversations, worktree bindings,
/// model/effort settings, and per-session permission modes survive app restarts.
public struct PersistedSessionArchive: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var focusedSessionID: String?
    public var sessions: [AgentSession]
    public var updatedAt: Date

    public init(
        version: Int = PersistedSessionArchive.currentVersion,
        focusedSessionID: String?,
        sessions: [AgentSession],
        updatedAt: Date = Date()
    ) {
        self.version = version
        self.focusedSessionID = focusedSessionID
        self.sessions = sessions
        self.updatedAt = updatedAt
    }
}

/// Atomic JSON file persistence for `AgentControlPlane` sessions.
public struct SessionStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() -> PersistedSessionArchive? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(PersistedSessionArchive.self, from: data)
        } catch {
            return nil
        }
    }

    public func save(_ archive: PersistedSessionArchive) {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(archive)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Non-fatal: session remains in memory even if disk write fails.
        }
    }
}
