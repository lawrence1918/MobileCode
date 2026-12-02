import Foundation

public struct HarnessStatus: Equatable, Sendable {
    public enum Install: Equatable, Sendable {
        case unknown
        case checking
        case notInstalled
        case installing
        case uninstalling
        case installed(version: String)
        case failed(String)

        public var isInstalled: Bool { if case .installed = self { return true } else { return false } }
        public var isBusy: Bool {
            switch self {
            case .checking, .installing, .uninstalling: return true
            default: return false
            }
        }
    }

    public enum Auth: Equatable, Sendable {
        case unknown
        case checking
        case loggedOut(String)
        case loggedIn(String)

        public var isLoggedIn: Bool { if case .loggedIn = self { return true } else { return false } }
    }

    public var install: Install = .unknown
    public var auth: Auth = .unknown
    public var hasStoredAPIKey = false

    public init() {}
}

/// A sign-in running in a guest PTY (`claude auth login`, `codex login`, `agy`, …).
public struct HarnessLogin: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case running
        case succeeded(String)
        case failed(String)
        case cancelled
    }

    public let kind: AgentProviderKind
    public let method: HarnessLoginMethod
    public let processSessionID: String
    /// Authorization URLs seen so far (PTY output, `$BROWSER` requests), newest last.
    public var urls: [URL] = []
    /// One-time code printed by device-code flows (codex --device-auth).
    public var userCode: String?
    public var phase: Phase = .running

    public var isActive: Bool { phase == .running }
}

public enum HarnessEvent: Equatable, Sendable {
    case status(AgentProviderKind, HarnessStatus)
    case login(HarnessLogin?)
    /// Finished install / uninstall (`ok` = exit code 0).
    case operationFinished(AgentProviderKind, operation: String, ok: Bool, detail: String)
    /// A guest process outside a managed login asked to open a URL (e.g. `/login` inside claude).
    case openURLRequest(URL, sessionID: String?)
}

public enum HarnessManagerError: Error, Equatable, Sendable, LocalizedError {
    case unknownHarness(String)
    case busy(String)
    case notInstalled(String)
    case noAPIKeySupport(String)
    case noArchiveSupport(String)

    public var errorDescription: String? {
        switch self {
        case .unknownHarness(let k): return "未知 harness：\(k)"
        case .busy(let m): return m
        case .notInstalled(let k): return "\(k) 尚未安装"
        case .noAPIKeySupport(let k): return "\(k) 不支持 API Key 登录"
        case .noArchiveSupport(let k): return "\(k) 不支持压缩包离线导入"
        }
    }
}

/// Installs, checks and signs in the guest agent CLIs (claude, codex, agy, dsh, opencode).
///
/// - Installs and interactive logins run as PTY processes so their output streams into the app's
///   terminal; completion arrives as `process.exited` on Channel 1.
/// - Status checks are one-shot `exec.run` calls.
/// - Login URLs are collected from the PTY output and from `guest.open_url` (PID 1's `$BROWSER`
///   shim); the UI opens them in the system authentication browser. OAuth redirects to the guest's
///   loopback reach the CLI through Slirp `hostfwd` plus PID 1's loopback relay.
public actor HarnessManager {
    public static let installSessionPrefix = "mc-install-"
    public static let loginSessionPrefix = "mc-login-"

    private let bus: GuestBusProtocol
    private let credentials: HarnessCredentialStore
    private let pollInterval: Duration

    private var statuses: [AgentProviderKind: HarnessStatus] = [:]
    private var login: HarnessLogin?
    private var loginTasks: [Task<Void, Never>] = []
    private var lineBuffer = ""
    private var exitWaiters: [String: CheckedContinuation<Int, Never>] = [:]
    private var exitedEarly: [String: Int] = [:]
    private var continuations: [UUID: AsyncStream<HarnessEvent>.Continuation] = [:]
    private var notificationTask: Task<Void, Never>?
    private let postLoginGraceScale: Double

    public init(bus: GuestBusProtocol,
                credentials: HarnessCredentialStore = KeychainHarnessCredentialStore(),
                pollInterval: Duration = .seconds(4),
                postLoginGraceScale: Double = 1) {
        self.bus = bus
        self.credentials = credentials
        self.pollInterval = pollInterval
        self.postLoginGraceScale = postLoginGraceScale
        for spec in HarnessCatalog.all {
            var s = HarnessStatus()
            s.hasStoredAPIKey = credentials.apiKey(for: spec.kind) != nil
            statuses[spec.kind] = s
        }
    }

    // MARK: Streams & snapshots

    public func events() -> AsyncStream<HarnessEvent> {
        let id = UUID()
        return AsyncStream { cont in
            continuations[id] = cont
            for spec in HarnessCatalog.all { cont.yield(.status(spec.kind, statuses[spec.kind] ?? HarnessStatus())) }
            cont.yield(.login(login))
            cont.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        }
    }

    public func status(for kind: AgentProviderKind) -> HarnessStatus { statuses[kind] ?? HarnessStatus() }
    public func currentLogin() -> HarnessLogin? { login }

    /// Environment merged into a harness launch (API keys the user stored for env injection).
    public func launchEnvironment(for kind: AgentProviderKind) -> [String: String] {
        guard let api = HarnessCatalog.spec(for: kind)?.apiKey, api.injectIntoEnvironment,
              let key = credentials.apiKey(for: kind) else { return [:] }
        return [api.envVar: key]
    }

    /// Call once the guest is up: routes `process.exited` / `guest.open_url` and starts the PTY scanner.
    public func attach() async {
        notificationTask?.cancel()
        let stream = await bus.notificationStream()
        notificationTask = Task { [weak self] in
            for await msg in stream {
                guard let self else { return }
                switch msg.method {
                case ACPMethod.processExited:
                    if let p = try? msg.params?.decode(ProcessExitedPayload.self) { await self.processExited(p) }
                case ACPMethod.guestOpenURL:
                    if let p = try? msg.params?.decode(GuestOpenURLPayload.self) { await self.guestOpenURL(p) }
                default:
                    break
                }
            }
        }
    }

    // MARK: Status

    /// Re-checks install state (and sign-in state of installed harnesses) for `kinds` (default: all).
    public func refresh(_ kinds: [AgentProviderKind]? = nil) async {
        let specs = HarnessCatalog.all.filter { kinds?.contains($0.kind) ?? true }
        for spec in specs where !(statuses[spec.kind]?.install.isBusy ?? false) {
            update(spec.kind) { $0.install = .checking }
        }
        for spec in specs {
            if case .installing = statuses[spec.kind]?.install { continue }
            if case .uninstalling = statuses[spec.kind]?.install { continue }
            let r = try? await exec(spec.versionScript, timeoutSeconds: 90)
            guard let r else {
                update(spec.kind) { $0.install = .unknown }
                continue
            }
            if r.exitCode == 0 {
                let v = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                update(spec.kind) { $0.install = .installed(version: v.isEmpty ? "installed" : v) }
                await refreshAuth(spec)
            } else if r.exitCode == 42 {
                let detail = (r.stdout.isEmpty ? r.stderr : r.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
                update(spec.kind) {
                    $0.install = .failed(detail.isEmpty ? "\(spec.binary) 无法执行，请重新安装" : detail)
                    $0.auth = .unknown
                }
            } else {
                update(spec.kind) {
                    $0.install = .notInstalled
                    $0.auth = $0.hasStoredAPIKey ? .loggedIn("API Key（钥匙串）") : .loggedOut("未安装")
                }
            }
        }
    }

    @discardableResult
    private func refreshAuth(_ spec: HarnessSpec) async -> Bool {
        guard let script = spec.authStatusScript else { return false }
        update(spec.kind) { if case .unknown = $0.auth { $0.auth = .checking } }
        guard let r = try? await exec(script, env: launchEnvironment(for: spec.kind), timeoutSeconds: 90) else {
            update(spec.kind) { $0.auth = .unknown }
            return false
        }
        let line = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = r.exitCode == 0
        update(spec.kind) { $0.auth = ok ? .loggedIn(line.isEmpty ? "已登录" : line) : .loggedOut(line.isEmpty ? "未登录" : line) }
        return ok
    }

    // MARK: Install / uninstall

    /// Runs the harness installer in a guest PTY; output streams to the app terminal.
    public func install(_ kind: AgentProviderKind) async throws {
        try await runScriptOperation(kind, op: "install")
    }

    /// Installs a harness from a prebuilt `.tar.gz` archive accessible inside the guest (e.g. via Virtio-9P `/workspace/.mc-imports/...`).
    public func installFromArchive(_ kind: AgentProviderKind, guestArchivePath: String) async throws {
        guard let spec = HarnessCatalog.spec(for: kind) else { throw HarnessManagerError.unknownHarness(kind.rawValue) }
        guard let script = spec.archiveInstallScript else { throw HarnessManagerError.noArchiveSupport(spec.binary) }
        try await runScriptOperation(kind, op: "install", scriptOverride: script, extraEnv: ["MC_ARCHIVE_PATH": guestArchivePath])
    }

    public func uninstall(_ kind: AgentProviderKind) async throws {
        try await runScriptOperation(kind, op: "uninstall")
    }

    private func runScriptOperation(
        _ kind: AgentProviderKind,
        op: String,
        scriptOverride: String? = nil,
        extraEnv: [String: String] = [:]
    ) async throws {
        guard let spec = HarnessCatalog.spec(for: kind) else { throw HarnessManagerError.unknownHarness(kind.rawValue) }
        if statuses[kind]?.install.isBusy == true, statuses[kind]?.install != .checking {
            throw HarnessManagerError.busy("\(spec.binary) 正在处理中")
        }
        if statuses.values.contains(where: { $0.install == .installing || $0.install == .uninstalling }) {
            throw HarnessManagerError.busy("已有安装任务在运行，请等待完成")
        }
        let installing = op == "install"
        update(kind) { $0.install = installing ? .installing : .uninstalling }
        let sid = Self.installSessionPrefix + kind.rawValue
        let script = scriptOverride ?? (installing ? spec.installScript : spec.uninstallScript)
        let code: Int
        do {
            code = try await spawnAndWait(sessionID: sid, harness: "install",
                                          command: "/bin/bash",
                                          args: ["-lc", script],
                                          env: extraEnv, cols: 120)
        } catch {
            update(kind) { $0.install = .failed(error.localizedDescription) }
            emit(.operationFinished(kind, operation: op, ok: false, detail: error.localizedDescription))
            throw error
        }
        update(kind) { $0.install = .checking }
        await refresh([kind])
        let postInstalled = statuses[kind]?.install.isInstalled == true
        let ok = code == 0 && (installing ? postInstalled : !postInstalled)
        if !ok, installing, !postInstalled {
            if case .failed = statuses[kind]?.install {
                // Keep the specific diagnostic message reported by `refresh`.
            } else {
                update(kind) {
                    $0.install = .failed(code == 0 ? "安装后未检测到可用可执行文件，详见终端输出" : "安装脚本退出码 \(code)，详见终端输出")
                }
            }
        }
        let detail: String
        if ok {
            detail = ""
        } else if case .failed(let reason) = statuses[kind]?.install {
            detail = reason
        } else {
            detail = "退出码 \(code)"
        }
        emit(.operationFinished(kind, operation: op, ok: ok, detail: detail))
    }

    // MARK: Login

    /// Starts an interactive sign-in in a guest PTY. The returned state also arrives as `.login`.
    @discardableResult
    public func startLogin(_ kind: AgentProviderKind, method: HarnessLoginMethod) async throws -> HarnessLogin {
        guard let spec = HarnessCatalog.spec(for: kind) else { throw HarnessManagerError.unknownHarness(kind.rawValue) }
        guard statuses[kind]?.install.isInstalled == true else { throw HarnessManagerError.notInstalled(spec.binary) }
        if let login, login.isActive { await cancelLogin() }
        let argv = spec.loginArgv(method)
        let sid = Self.loginSessionPrefix + kind.rawValue
        let state = HarnessLogin(kind: kind, method: method, processSessionID: sid)
        login = state
        lineBuffer = ""
        emit(.login(state))

        // Subscribe to PTY output before spawning so the first URL is not missed.
        let pty = await bus.ptyOutputStream()
        loginTasks.append(Task { [weak self] in
            for await chunk in pty {
                guard let self else { return }
                if await !(self.ingestLoginOutput(chunk)) { return }
            }
        })
        do {
            let spawned: ProcessSpawnResult = try await bus.call(
                method: ACPMethod.processSpawn,
                params: ProcessSpawnParams(sessionID: sid, harness: "login", command: argv[0],
                                           args: Array(argv.dropFirst()), cwd: "/root",
                                           env: launchEnvironment(for: kind), rows: 40, cols: 200, attachPTY: true),
                timeoutSeconds: 30
            )
            _ = spawned
        } catch {
            finishLogin(.failed("无法启动 \(argv.joined(separator: " "))：\(error.localizedDescription)"))
            throw error
        }
        loginTasks.append(Task { [weak self] in await self?.pollLogin(sessionID: sid) })
        return state
    }

    /// Types `code` (an authorization code the user copied) into the login PTY.
    public func submitLoginInput(_ text: String) async throws {
        guard login?.isActive == true else { return }
        try await bus.writePTYInput(Data((text + "\r").utf8))
    }

    /// Stops the login process. `failure` marks it failed (e.g. timeout) instead of cancelled.
    public func cancelLogin(failure: String? = nil) async {
        guard let current = login, current.isActive else { return }
        let _: JSONValue? = try? await bus.call(method: ACPMethod.processKill,
                                                params: ProcessControlParams(sessionID: current.processSessionID, signal: "SIGTERM"),
                                                timeoutSeconds: 10)
        finishLogin(failure.map { .failed($0) } ?? .cancelled)
    }

    /// Dismisses a finished login from the UI state.
    public func clearLogin() {
        guard login?.isActive != true else { return }
        login = nil
        emit(.login(nil))
    }

    private func pollLogin(sessionID: String) async {
        let deadline = ContinuousClock.now + .seconds(20 * 60)
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: pollInterval)
            guard let current = login, current.isActive, current.processSessionID == sessionID,
                  let spec = HarnessCatalog.spec(for: current.kind) else { return }
            if await refreshAuth(spec) {
                // The credential file appears before the CLI finishes its post-auth setup (agy keeps
                // writing state for several seconds; killing it early crashed it). Report success now,
                // stop the login PTY only after a grace period if it is still running.
                let grace: Duration = (current.method == .googleAccount ? .seconds(20) : .seconds(4)) * postLoginGraceScale
                if case .loggedIn(let d) = statuses[current.kind]?.auth { finishLogin(.succeeded(d)) }
                Task { [weak self] in
                    try? await Task.sleep(for: grace)
                    await self?.stopFinishedLoginProcess(sessionID)
                }
                return
            }
        }
        if login?.isActive == true { await cancelLogin(failure: "登录超时（20 分钟）") }
    }

    private func stopFinishedLoginProcess(_ sessionID: String) async {
        // A new login reusing the same PTY id may have started meanwhile; leave it alone.
        if let l = login, l.isActive, l.processSessionID == sessionID { return }
        let _: JSONValue? = try? await bus.call(method: ACPMethod.processKill,
                                                params: ProcessControlParams(sessionID: sessionID, signal: "SIGTERM"),
                                                timeoutSeconds: 10)
    }

    private func loginProcessExited(code: Int) async {
        guard let current = login, current.isActive, let spec = HarnessCatalog.spec(for: current.kind) else { return }
        if await refreshAuth(spec), case .loggedIn(let d) = statuses[current.kind]?.auth {
            finishLogin(.succeeded(d))
        } else {
            finishLogin(.failed(code == 0 ? "登录进程已退出，但未检测到登录状态" : "登录进程退出（\(code)），详见终端输出"))
        }
    }

    private func finishLogin(_ phase: HarnessLogin.Phase) {
        guard login?.isActive == true else { return }
        login?.phase = phase
        for t in loginTasks { t.cancel() }
        loginTasks.removeAll()
        emit(.login(login))
    }

    /// Returns false once the login ended (stops the PTY subscription).
    private func ingestLoginOutput(_ chunk: Data) -> Bool {
        guard login?.isActive == true else { return false }
        guard let text = String(data: chunk, encoding: .utf8) else { return true }
        // OSC 8 hyperlinks carry the full URL even when the visible text is shortened.
        let osc = Self.osc8URLs(in: text)
        lineBuffer += OAuthInterceptor.stripANSIEscapes(text)
        if lineBuffer.count > 32_768 { lineBuffer = String(lineBuffer.suffix(16_384)) }
        var lines = lineBuffer.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
        lineBuffer = lines.popLast() ?? ""
        var urls = osc
        var code: String?
        for line in lines {
            urls += Self.httpsURLs(in: line)
            if code == nil, login?.method == .codexDeviceCode { code = Self.deviceCode(in: line) }
        }
        for url in urls { addLoginURL(url) }
        if let code, login?.userCode != code {
            login?.userCode = code
            emit(.login(login))
        }
        return true
    }

    private func addLoginURL(_ url: URL) {
        guard var current = login, current.isActive, !current.urls.contains(url) else { return }
        current.urls.append(url)
        login = current
        emit(.login(current))
    }

    // MARK: API keys & logout

    /// Saves (or clears, with nil / empty) the API key for `kind` and applies it in the guest if needed.
    public func setAPIKey(_ key: String?, for kind: AgentProviderKind) async throws {
        guard let spec = HarnessCatalog.spec(for: kind) else { throw HarnessManagerError.unknownHarness(kind.rawValue) }
        guard let api = spec.apiKey else { throw HarnessManagerError.noAPIKeySupport(spec.binary) }
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        credentials.setAPIKey(trimmed, for: kind)
        update(kind) { $0.hasStoredAPIKey = !(trimmed ?? "").isEmpty }
        if let trimmed, !trimmed.isEmpty, let apply = api.applyScript {
            guard statuses[kind]?.install.isInstalled == true else { throw HarnessManagerError.notInstalled(spec.binary) }
            let r = try await exec(apply, env: ["MC_API_KEY": trimmed], timeoutSeconds: 120)
            if r.exitCode != 0 {
                throw HarnessManagerError.busy("\(spec.binary) 拒绝了 API Key：\((r.stderr + r.stdout).trimmingCharacters(in: .whitespacesAndNewlines).suffix(200))")
            }
        }
        if statuses[kind]?.install.isInstalled == true {
            await refreshAuth(spec)
        } else {
            update(kind) { $0.auth = $0.hasStoredAPIKey ? .loggedIn("API Key（钥匙串）") : .loggedOut("未安装") }
        }
    }

    /// Signs the CLI out (its own logout command) and forgets the stored API key.
    public func logout(_ kind: AgentProviderKind) async {
        guard let spec = HarnessCatalog.spec(for: kind) else { return }
        credentials.setAPIKey(nil, for: kind)
        update(kind) { $0.hasStoredAPIKey = false }
        if let script = spec.logoutScript, statuses[kind]?.install.isInstalled == true {
            _ = try? await exec(script, timeoutSeconds: 60)
        }
        if statuses[kind]?.install.isInstalled == true { await refreshAuth(spec) }
        else { update(kind) { $0.auth = .loggedOut("未安装") } }
    }

    // MARK: Guest notifications

    private func processExited(_ p: ProcessExitedPayload) async {
        if let waiter = exitWaiters.removeValue(forKey: p.sessionID) {
            waiter.resume(returning: p.exitCode)
        } else if p.sessionID.hasPrefix(Self.installSessionPrefix) {
            exitedEarly[p.sessionID] = p.exitCode
        }
        if let current = login, current.isActive, current.processSessionID == p.sessionID {
            await loginProcessExited(code: p.exitCode)
        }
    }

    private func guestOpenURL(_ p: GuestOpenURLPayload) {
        guard let url = URL(string: p.url), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return }
        if let current = login, current.isActive, p.sessionID == nil || p.sessionID == "" || p.sessionID == current.processSessionID {
            addLoginURL(url)
        } else {
            emit(.openURLRequest(url, sessionID: p.sessionID))
        }
    }

    /// An OAuth URL spotted in a regular session's PTY output (e.g. `/login` typed inside claude).
    public func noteDetectedAuthURL(_ url: URL) {
        if login?.isActive == true { addLoginURL(url) } else { emit(.openURLRequest(url, sessionID: nil)) }
    }

    // MARK: Plumbing

    private func exec(_ script: String, env: [String: String] = [:], timeoutSeconds: Int64) async throws -> ExecRunResult {
        var full = env
        full["HOME"] = full["HOME"] ?? "/root"
        full["PATH"] = full["PATH"] ?? "/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        return try await bus.call(
            method: ACPMethod.execRun,
            params: ExecRunParams(command: script, shell: true, cwd: "/root", env: full, timeoutMs: timeoutSeconds * 1000),
            timeoutSeconds: TimeInterval(timeoutSeconds + 15)
        )
    }

    private func spawnAndWait(sessionID: String, harness: String, command: String, args: [String],
                              env: [String: String], cols: UInt16) async throws -> Int {
        exitedEarly[sessionID] = nil
        let _: ProcessSpawnResult = try await bus.call(
            method: ACPMethod.processSpawn,
            params: ProcessSpawnParams(sessionID: sessionID, harness: harness, command: command, args: args,
                                       cwd: "/root", env: env, rows: 40, cols: cols, attachPTY: true),
            timeoutSeconds: 30
        )
        if let code = exitedEarly.removeValue(forKey: sessionID) { return code }
        return await withCheckedContinuation { cont in exitWaiters[sessionID] = cont }
    }

    private func update(_ kind: AgentProviderKind, _ change: (inout HarnessStatus) -> Void) {
        var s = statuses[kind] ?? HarnessStatus()
        let before = s
        change(&s)
        statuses[kind] = s
        if s != before { emit(.status(kind, s)) }
    }

    private func emit(_ e: HarnessEvent) {
        for c in continuations.values { c.yield(e) }
    }

    private func removeSubscriber(_ id: UUID) { continuations.removeValue(forKey: id) }

    // MARK: Parsing (public for tests)

    public nonisolated static func httpsURLs(in line: String) -> [URL] {
        guard let re = try? NSRegularExpression(pattern: #"https://[^\s"'<>\]\)│]+"#) else { return [] }
        let ns = line as NSString
        return re.matches(in: line, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            var s = ns.substring(with: m.range)
            while let last = s.last, ".,;:".contains(last) { s.removeLast() }
            return URL(string: s)
        }
    }

    public nonisolated static func osc8URLs(in raw: String) -> [URL] {
        guard let re = try? NSRegularExpression(pattern: #"\x1B\]8;[^;\x07\x1B]*;(https://[^\x07\x1B]+)"#) else { return [] }
        let ns = raw as NSString
        return re.matches(in: raw, range: NSRange(location: 0, length: ns.length)).compactMap {
            URL(string: ns.substring(with: $0.range(at: 1)))
        }
    }

    /// Device codes such as `EZ5Z-2WBRJ` (codex --device-auth).
    public nonisolated static func deviceCode(in line: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: #"^\s*([A-Z0-9]{4}-[A-Z0-9]{4,6})\s*$"#) else { return nil }
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }
}
