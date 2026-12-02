import Foundation

extension GitWorktreeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .backendUnavailable(let m): return "Git 不可用：\(m)"
        case .gitOperationFailed(let m): return "Git 操作失败：\(m)"
        case .repositoryOutsideWorkspaceRoot(let p): return "仓库不在 Workspaces 目录内：\(p)"
        }
    }
}

/// Runs git inside the Debian guest (`exec.run`) on the Virtio-9P share, for iOS builds where
/// libgit2 is not linked. Host paths under `Documents/Workspaces` map to `/workspace/...`; paths are
/// passed through environment variables so nothing needs shell quoting.
public struct GuestGitBackend: GitOperationsBackend {
    private let bus: GuestBusProtocol
    private let hostRoot: String
    private let guestRoot: String

    public init(bus: GuestBusProtocol, workspacesRootURL: URL, guestMountPoint: String = "/workspace") {
        self.bus = bus
        self.hostRoot = workspacesRootURL.resolvingSymlinksInPath().standardizedFileURL.path
        self.guestRoot = guestMountPoint
    }

    func guestPath(_ hostPath: String) throws -> String {
        let p = URL(fileURLWithPath: hostPath).resolvingSymlinksInPath().standardizedFileURL.path
        if p == hostRoot { return guestRoot }
        guard p.hasPrefix(hostRoot + "/") else { throw GitWorktreeError.repositoryOutsideWorkspaceRoot(p) }
        return guestRoot + "/" + p.dropFirst(hostRoot.count + 1)
    }

    public func addWorktree(repoPath: String, worktreeName: String, worktreePath: String, branchName: String) async throws {
        _ = try await git(#"git -C "$MC_REPO" worktree add -q -b "$MC_BRANCH" "$MC_WT""#,
                          env: ["MC_REPO": guestPath(repoPath), "MC_WT": guestPath(worktreePath), "MC_BRANCH": branchName])
    }

    public func removeWorktree(repoPath: String, worktreeName: String, worktreePath: String) async throws {
        _ = try await git(#"git -C "$MC_REPO" worktree remove --force "$MC_WT""#,
                          env: ["MC_REPO": guestPath(repoPath), "MC_WT": guestPath(worktreePath)])
    }

    public func unifiedDiff(worktreePath: String) async throws -> String {
        // Tracked changes against HEAD, then untracked files as new-file diffs, without touching the index.
        try await git(#"""
        cd "$MC_WT" || exit 1
        git diff HEAD
        git ls-files --others --exclude-standard -z | while IFS= read -r -d '' f; do
          git diff --no-index -- /dev/null "$f"
        done
        exit 0
        """#, env: ["MC_WT": guestPath(worktreePath)])
    }

    public func initRepository(path: String) async throws {
        _ = try await git(#"""
        git init -q -b main "$MC_REPO" &&
        git -C "$MC_REPO" -c user.name=MobileCode -c user.email=mobilecode@localhost commit -q --allow-empty -m "Initial commit"
        """#, env: ["MC_REPO": guestPath(path)])
    }

    private func git(_ script: String, env: [String: String]) async throws -> String {
        var full = env
        full["HOME"] = "/root"
        full["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        let r: ExecRunResult
        do {
            r = try await bus.call(method: ACPMethod.execRun,
                                   params: ExecRunParams(command: script, shell: true, cwd: guestRoot, env: full, timeoutMs: 120_000),
                                   timeoutSeconds: 135)
        } catch {
            throw GitWorktreeError.backendUnavailable("虚拟机未就绪（\(error.localizedDescription)）")
        }
        guard r.exitCode == 0 else {
            let msg = (r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitWorktreeError.gitOperationFailed(msg.isEmpty ? "exit \(r.exitCode)" : String(msg.suffix(400)))
        }
        return r.stdout
    }
}
