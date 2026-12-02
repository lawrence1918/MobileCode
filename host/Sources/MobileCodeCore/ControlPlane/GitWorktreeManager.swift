import Foundation
import CGit2Bridge

public enum DiffLineKind: String, Codable, Equatable, Sendable {
    case context
    case addition
    case deletion
}

public struct DiffLine: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let kind: DiffLineKind
    public let oldLineNumber: Int?
    public let newLineNumber: Int?
    public let content: String

    public init(
        id: UUID = UUID(),
        kind: DiffLineKind,
        oldLineNumber: Int?,
        newLineNumber: Int?,
        content: String
    ) {
        self.id = id
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.content = content
    }
}

public struct DiffHunk: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let header: String
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let lines: [DiffLine]

    public init(
        id: UUID = UUID(),
        header: String,
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int,
        lines: [DiffLine]
    ) {
        self.id = id
        self.header = header
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.lines = lines
    }
}

public enum FileChangeStatus: String, Codable, Equatable, Sendable {
    case added
    case modified
    case deleted
    case renamed
}

/// Structured file diff consumed directly by the SwiftUI Native Diff Reviewer.
public struct FileDiff: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let oldPath: String
    public let newPath: String
    public let status: FileChangeStatus
    public let additions: Int
    public let deletions: Int
    public let hunks: [DiffHunk]

    public var displayPath: String {
        newPath == "/dev/null" ? oldPath : newPath
    }

    public init(
        oldPath: String,
        newPath: String,
        status: FileChangeStatus,
        additions: Int,
        deletions: Int,
        hunks: [DiffHunk]
    ) {
        self.id = "\(oldPath)->\(newPath)"
        self.oldPath = oldPath
        self.newPath = newPath
        self.status = status
        self.additions = additions
        self.deletions = deletions
        self.hunks = hunks
    }
}

public struct WorktreeDescriptor: Codable, Equatable, Sendable {
    public let taskID: String
    public let worktreeName: String
    public let branchName: String
    public let repositoryHostPath: String
    public let worktreeHostPath: String
    public let worktreeGuestPath: String

    public init(
        taskID: String,
        worktreeName: String,
        branchName: String,
        repositoryHostPath: String,
        worktreeHostPath: String,
        worktreeGuestPath: String
    ) {
        self.taskID = taskID
        self.worktreeName = worktreeName
        self.branchName = branchName
        self.repositoryHostPath = repositoryHostPath
        self.worktreeHostPath = worktreeHostPath
        self.worktreeGuestPath = worktreeGuestPath
    }
}

public enum GitWorktreeError: Error, Equatable, Sendable {
    case backendUnavailable(String)
    case gitOperationFailed(String)
    case repositoryOutsideWorkspaceRoot(String)
}

public protocol GitOperationsBackend: Sendable {
    func addWorktree(repoPath: String, worktreeName: String, worktreePath: String, branchName: String) async throws
    func removeWorktree(repoPath: String, worktreeName: String, worktreePath: String) async throws
    func unifiedDiff(worktreePath: String) async throws -> String
    /// `git init` plus an empty initial commit (worktrees need a HEAD to branch from).
    func initRepository(path: String) async throws
}

/// Production iOS backend using statically linked `libgit2` via `CGit2Bridge` (zero `fork/exec`).
public final class LibGit2Backend: GitOperationsBackend {
    public init() {
        _ = mc_git2_global_init()
    }

    public func addWorktree(repoPath: String, worktreeName: String, worktreePath: String, branchName: String) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = repoPath.withCString { r in
            worktreeName.withCString { n in
                worktreePath.withCString { p in
                    branchName.withCString { b in
                        mc_git2_worktree_add(r, n, p, b, &errBuf, errBuf.count)
                    }
                }
            }
        }
        if rc != 0 {
            throw GitWorktreeError.gitOperationFailed(String(cString: errBuf))
        }
    }

    public func removeWorktree(repoPath: String, worktreeName: String, worktreePath: String) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = repoPath.withCString { r in
            worktreeName.withCString { n in
                mc_git2_worktree_prune(r, n, &errBuf, errBuf.count)
            }
        }
        if rc != 0 {
            throw GitWorktreeError.gitOperationFailed(String(cString: errBuf))
        }
        try? FileManager.default.removeItem(atPath: worktreePath)
    }

    public func unifiedDiff(worktreePath: String) throws -> String {
        var outPtr: UnsafeMutablePointer<CChar>?
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = worktreePath.withCString { p in
            mc_git2_diff_workdir_patch(p, &outPtr, &errBuf, errBuf.count)
        }
        guard rc == 0 else {
            throw GitWorktreeError.gitOperationFailed(String(cString: errBuf))
        }
        defer {
            if let outPtr { mc_git2_free_string(outPtr) }
        }
        return outPtr.map { String(cString: $0) } ?? ""
    }

    public func initRepository(path: String) throws {
        throw GitWorktreeError.gitOperationFailed("libgit2 backend cannot create repositories")
    }
}

#if os(macOS)
/// macOS development & test backend shelling out to `/usr/bin/git` when `libgit2.a` isn't linked.
public final class MacOSSystemGitBackend: GitOperationsBackend {
    public init() {}

    public func addWorktree(repoPath: String, worktreeName: String, worktreePath: String, branchName: String) throws {
        _ = worktreeName
        _ = try runGit(["-C", repoPath, "worktree", "add", "-b", branchName, worktreePath])
    }

    public func removeWorktree(repoPath: String, worktreeName: String, worktreePath: String) throws {
        _ = worktreeName
        _ = try runGit(["-C", repoPath, "worktree", "remove", "--force", worktreePath])
    }

    public func unifiedDiff(worktreePath: String) throws -> String {
        // Tracked modifications against HEAD + untracked files synthesized cleanly
        let tracked = try runGit(["-C", worktreePath, "diff", "HEAD"])
        let untrackedRaw = try runGit(["-C", worktreePath, "ls-files", "--others", "--exclude-standard"])
        var combined = tracked
        for relPath in untrackedRaw.split(separator: "\n").map(String.init) where !relPath.isEmpty {
            let full = (worktreePath as NSString).appendingPathComponent(relPath)
            if let text = try? String(contentsOfFile: full, encoding: .utf8) {
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                combined += "\ndiff --git a/\(relPath) b/\(relPath)\n"
                combined += "new file mode 100644\n"
                combined += "--- /dev/null\n"
                combined += "+++ b/\(relPath)\n"
                combined += "@@ -0,0 +1,\(lines.count) @@\n"
                for line in lines {
                    combined += "+\(line)\n"
                }
            }
        }
        return combined
    }

    public func initRepository(path: String) throws {
        _ = try runGit(["init", "-q", "-b", "main", path])
        _ = try runGit(["-C", path, "-c", "user.name=MobileCode", "-c", "user.email=mobilecode@localhost",
                        "commit", "-q", "--allow-empty", "-m", "Initial commit"])
    }

    private func runGit(_ args: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        if proc.terminationStatus != 0 {
            let errMsg = String(data: errData, encoding: .utf8) ?? "git exited with \(proc.terminationStatus)"
            throw GitWorktreeError.gitOperationFailed(errMsg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }
}
#endif

/// Layer 4 Git Worktree Isolation & Zero-Copy Diff Manager.
/// Operates directly on the host's `Documents/Workspaces` directory (shared via Virtio-9P to `/workspace`).
public actor GitWorktreeManager {
    public let workspacesRootURL: URL
    public let guestMountPoint: String
    private let backend: GitOperationsBackend

    public init(
        workspacesRootURL: URL,
        guestMountPoint: String = "/workspace",
        backend: GitOperationsBackend? = nil
    ) {
        self.workspacesRootURL = workspacesRootURL.resolvingSymlinksInPath().standardizedFileURL
        self.guestMountPoint = guestMountPoint
        if let backend {
            self.backend = backend
        } else if mc_git2_is_available() {
            self.backend = LibGit2Backend()
        } else {
            #if os(macOS)
            self.backend = MacOSSystemGitBackend()
            #else
            self.backend = LibGit2Backend()
            #endif
        }
    }

    /// Create an isolated Git worktree for a parallel agent task.
    /// Places the worktree inside `<Documents/Workspaces>/.worktrees/<repoName>-<taskID>` so it is
    /// immediately accessible to the Debian guest under `/workspace/.worktrees/<repoName>-<taskID>`.
    public func createWorktree(forRepository repoHostURL: URL, taskID: String) async throws -> WorktreeDescriptor {
        let stdRepo = repoHostURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = workspacesRootURL.path
        guard stdRepo.path == rootPath || stdRepo.path.hasPrefix(rootPath + "/") else {
            throw GitWorktreeError.repositoryOutsideWorkspaceRoot(stdRepo.path)
        }

        let safeTaskID = taskID.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "-", options: .regularExpression)
        let repoName = stdRepo.lastPathComponent
        let wtName = "\(repoName)-\(safeTaskID)"
        let branchName = "mobilecode/\(safeTaskID)"

        let worktreesDir = workspacesRootURL.appendingPathComponent(".worktrees", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreesDir, withIntermediateDirectories: true)

        let wtHostURL = worktreesDir.appendingPathComponent(wtName, isDirectory: true)
        try await backend.addWorktree(
            repoPath: stdRepo.path,
            worktreeName: wtName,
            worktreePath: wtHostURL.path,
            branchName: branchName
        )

        let guestPath = try hostPathToGuestPath(wtHostURL.path)
        return WorktreeDescriptor(
            taskID: safeTaskID,
            worktreeName: wtName,
            branchName: branchName,
            repositoryHostPath: stdRepo.path,
            worktreeHostPath: wtHostURL.path,
            worktreeGuestPath: guestPath
        )
    }

    /// Remove and prune a finished or discarded task worktree.
    public func removeWorktree(_ descriptor: WorktreeDescriptor) async throws {
        try await backend.removeWorktree(
            repoPath: descriptor.repositoryHostPath,
            worktreeName: descriptor.worktreeName,
            worktreePath: descriptor.worktreeHostPath
        )
    }

    /// Compute structured `FileDiff`s directly from host Virtio-9P storage (zero-copy) for SwiftUI Diff Reviewer.
    public func diffWorktree(atHostPath worktreeHostPath: String) async throws -> [FileDiff] {
        let patch = try await backend.unifiedDiff(worktreePath: worktreeHostPath)
        return UnifiedDiffParser.parse(patch)
    }

    /// Creates `Workspaces/<name>` as a new Git repository with an empty initial commit.
    public func createRepository(named rawName: String) async throws -> URL {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.hasPrefix("."), name.range(of: #"^[A-Za-z0-9._\-\p{Han}]+$"#, options: .regularExpression) != nil else {
            throw GitWorktreeError.gitOperationFailed("仓库名只能包含字母、数字、汉字、点、下划线和连字符")
        }
        let url = workspacesRootURL.appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.appendingPathComponent(".git").path) {
            throw GitWorktreeError.gitOperationFailed("仓库 \(name) 已存在")
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try await backend.initRepository(path: url.path)
        return url
    }

    /// Map a host path inside `Documents/Workspaces` to its guest `/workspace` path.
    public nonisolated func hostPathToGuestPath(_ hostPath: String) throws -> String {
        let stdHost = URL(fileURLWithPath: hostPath).resolvingSymlinksInPath().standardizedFileURL.path
        let stdRoot = workspacesRootURL.resolvingSymlinksInPath().standardizedFileURL.path
        if stdHost == stdRoot {
            return guestMountPoint
        }
        guard stdHost.hasPrefix(stdRoot + "/") else {
            throw GitWorktreeError.repositoryOutsideWorkspaceRoot(stdHost)
        }
        let rel = String(stdHost.dropFirst(stdRoot.count + 1))
        return "\(guestMountPoint)/\(rel)"
    }

    /// Map a guest `/workspace/...` path back to the iOS host filesystem path.
    public nonisolated func guestPathToHostPath(_ guestPath: String) -> String? {
        if guestPath == guestMountPoint {
            return workspacesRootURL.path
        }
        guard guestPath.hasPrefix(guestMountPoint + "/") else { return nil }
        let rel = String(guestPath.dropFirst(guestMountPoint.count + 1))
        return workspacesRootURL.appendingPathComponent(rel).standardizedFileURL.path
    }
}

/// Pure-Swift unified diff (`git diff` / `libgit2`) parser producing structured `FileDiff` models.
public enum UnifiedDiffParser {
    public static func parse(_ patch: String) -> [FileDiff] {
        var diffs: [FileDiff] = []
        let lines = patch.components(separatedBy: .newlines)

        var currentOldPath: String?
        var currentNewPath: String?
        var currentStatus: FileChangeStatus = .modified
        var currentHunks: [DiffHunk] = []
        var currentAdditions = 0
        var currentDeletions = 0

        var hunkHeader: String?
        var hunkOldStart = 0, hunkOldCount = 0, hunkNewStart = 0, hunkNewCount = 0
        var curOldLine = 0, curNewLine = 0
        var hunkLines: [DiffLine] = []

        func flushHunk() {
            if let hdr = hunkHeader {
                currentHunks.append(DiffHunk(
                    header: hdr,
                    oldStart: hunkOldStart,
                    oldCount: hunkOldCount,
                    newStart: hunkNewStart,
                    newCount: hunkNewCount,
                    lines: hunkLines
                ))
            }
            hunkHeader = nil
            hunkLines = []
        }

        func flushFile() {
            flushHunk()
            if let oldP = currentOldPath, let newP = currentNewPath {
                diffs.append(FileDiff(
                    oldPath: oldP,
                    newPath: newP,
                    status: currentStatus,
                    additions: currentAdditions,
                    deletions: currentDeletions,
                    hunks: currentHunks
                ))
            }
            currentOldPath = nil
            currentNewPath = nil
            currentStatus = .modified
            currentHunks = []
            currentAdditions = 0
            currentDeletions = 0
        }

        for line in lines {
            if line.hasPrefix("diff --git ") {
                flushFile()
                let parts = line.split(separator: " ")
                if parts.count >= 4 {
                    currentOldPath = stripDiffPrefix(String(parts[2]))
                    currentNewPath = stripDiffPrefix(String(parts[3]))
                }
            } else if line.hasPrefix("new file mode ") {
                currentStatus = .added
            } else if line.hasPrefix("deleted file mode ") {
                currentStatus = .deleted
            } else if line.hasPrefix("rename from ") {
                currentStatus = .renamed
            } else if line.hasPrefix("--- ") {
                let p = String(line.dropFirst(4))
                currentOldPath = p == "/dev/null" ? "/dev/null" : stripDiffPrefix(p)
            } else if line.hasPrefix("+++ ") {
                let p = String(line.dropFirst(4))
                currentNewPath = p == "/dev/null" ? "/dev/null" : stripDiffPrefix(p)
            } else if line.hasPrefix("@@ ") {
                flushHunk()
                hunkHeader = line
                let (os, oc, ns, nc) = parseHunkHeader(line)
                hunkOldStart = os; hunkOldCount = oc
                hunkNewStart = ns; hunkNewCount = nc
                curOldLine = os; curNewLine = ns
            } else if hunkHeader != nil {
                if line.hasPrefix("+") {
                    currentAdditions += 1
                    hunkLines.append(DiffLine(
                        kind: .addition,
                        oldLineNumber: nil,
                        newLineNumber: curNewLine,
                        content: String(line.dropFirst())
                    ))
                    curNewLine += 1
                } else if line.hasPrefix("-") {
                    currentDeletions += 1
                    hunkLines.append(DiffLine(
                        kind: .deletion,
                        oldLineNumber: curOldLine,
                        newLineNumber: nil,
                        content: String(line.dropFirst())
                    ))
                    curOldLine += 1
                } else if line.hasPrefix(" ") {
                    hunkLines.append(DiffLine(
                        kind: .context,
                        oldLineNumber: curOldLine,
                        newLineNumber: curNewLine,
                        content: String(line.dropFirst())
                    ))
                    curOldLine += 1
                    curNewLine += 1
                }
            }
        }

        flushFile()
        return diffs
    }

    private static func stripDiffPrefix(_ s: String) -> String {
        if s.hasPrefix("a/") || s.hasPrefix("b/") {
            return String(s.dropFirst(2))
        }
        return s
    }

    private static func parseHunkHeader(_ line: String) -> (Int, Int, Int, Int) {
        let pattern = #"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
            return (1, 0, 1, 0)
        }
        func num(_ idx: Int, defaultVal: Int) -> Int {
            let r = match.range(at: idx)
            guard r.location != NSNotFound, let sr = Range(r, in: line), let v = Int(line[sr]) else {
                return defaultVal
            }
            return v
        }
        return (num(1, defaultVal: 1), num(2, defaultVal: 1), num(3, defaultVal: 1), num(4, defaultVal: 1))
    }
}
