import SwiftUI
import MobileCodeCore

/// Offline data + scripted agent turns used when no guest image is bundled.
/// Lets designers and testers exercise every screen (cards, right-half pane, approvals, skins) without a VM.
@MainActor
final class DemoScript {
    let root: URL
    private var counter = 0

    nonisolated static let scheduler = HarnessScheduler(bus: VirtioSerialBus(), maxActiveHarnesses: HarnessScheduler.defaultMaxActiveHarnesses, vmMemoryLimitMB: 2688)

    init(root: URL) { self.root = root }

    static func repositories(root: URL) -> [URL] {
        ["mobilecode-web", "dotfiles", "rust-playground"].map { root.appendingPathComponent($0) }
    }

    private func session(_ id: String, _ title: String, repo: String, provider: AgentProviderKind, model: String?,
                         state: HarnessRuntimeState, messages: [CanonicalMessage], handoffs: [ProviderHandoffRecord] = [],
                         minutesAgo: Double) -> AgentSession {
        let wt = root.appendingPathComponent(".worktrees/\(id)").path
        return AgentSession(id: id, title: title, repositoryPath: root.appendingPathComponent(repo).path,
                            worktreePath: wt, guestWorktreePath: "/workspace/.worktrees/\(id)",
                            gitBranch: "mobilecode/\(id)", activeProvider: provider, activeModelID: model,
                            runtimeState: state, guestPID: state == .active ? 412 : nil, messages: messages,
                            handoffHistory: handoffs, createdAt: Date(timeIntervalSinceNow: -minutesAgo * 60 - 600),
                            lastActiveAt: Date(timeIntervalSinceNow: -minutesAgo * 60))
    }

    func seed(into model: AppModel) {
        let t0 = Date(timeIntervalSinceNow: -900)
        func m(_ role: MessageRole, _ p: AgentProviderKind, _ text: String, tool: String? = nil, _ offset: Double) -> CanonicalMessage {
            CanonicalMessage(role: role, provider: p, modelID: nil, content: text, toolName: tool, createdAt: t0.addingTimeInterval(offset))
        }
        let s1 = session("sess-4f2a91c0", "修复登录页闪烁", repo: "mobilecode-web", provider: .claudeCode, model: "claude-sonnet-5-5",
                         state: .active, messages: [
                            m(.user, .codex, "登录页在深色模式下首次加载会闪白，帮我查一下原因", 0),
                            m(.tool, .codex, "rg -n \"prefers-color-scheme\" src", tool: "bash", 20),
                            m(.assistant, .codex, "问题出在 `ThemeProvider` 在 hydration 之后才读取 `localStorage`，首帧使用了默认浅色主题。", 40),
                            m(.user, .claudeCode, "继续，把主题解析挪到 `index.html` 的内联脚本里，然后跑一下构建", 300),
                            m(.tool, .claudeCode, "src/theme/ThemeProvider.tsx", tool: "edit", 330),
                            m(.tool, .claudeCode, "index.html", tool: "edit", 340),
                            m(.assistant, .claudeCode, """
                            已完成修改：

                            1. 在 `index.html` 中加入阻塞式内联脚本，首帧前写入 `data-theme`
                            2. `ThemeProvider` 改为读取 `document.documentElement.dataset.theme` 作为初始值
                            3. 移除了 `useEffect` 中的二次切换，避免闪烁

                            接下来需要运行 `npm run build` 验证产物，请在下方审批。
                            """, 360),
                         ], handoffs: [
                            ProviderHandoffRecord(fromProvider: .codex, toProvider: .claudeCode, targetModelID: "claude-sonnet-5-5",
                                                  reason: "codex 额度用尽", handoffSummary: "2 files changed", timestamp: t0.addingTimeInterval(200)),
                         ], minutesAgo: 1)
        let s2 = session("sess-b81e03d7", "重构 diff 解析器", repo: "rust-playground", provider: .nativeAPI, model: "deepseek/deepseek-chat",
                         state: .idle, messages: [
                            m(.user, .nativeAPI, "把 unified diff 解析拆成 tokenizer 和 builder 两层", 0),
                            m(.tool, .nativeAPI, "src/diff/mod.rs", tool: "read_file", 10),
                            m(.tool, .nativeAPI, "cargo test -q diff::", tool: "run_shell", 30),
                            m(.assistant, .nativeAPI, "拆分完成，`cargo test` 全部通过（23 passed）。", 50),
                         ], minutesAgo: 26)
        let s3 = session("sess-0c77d5e2", "debian shell", repo: "dotfiles", provider: .interactiveShell, model: nil,
                         state: .frozen, messages: [], minutesAgo: 95)
        model.demoSetSessions([s1, s2, s3])
        model.selectedSessionID = s1.id

        model.demoSetApprovals([
            PendingApproval(id: "apr-1", sessionID: s1.id, actionType: "shell.exec",
                            command: "rm -rf node_modules/.vite && npm run build", filePath: nil,
                            cwd: s1.guestWorktreePath, riskLevel: .high,
                            riskReasons: ["递归删除 (rm -rf)", "会执行 package.json 中的脚本"]),
        ])
        model.demoSetMemory(MemoryStatusReport(hostFootprintMB: 212, hostAvailableMB: 1840, guestUsedMB: 268, guestTotalMB: 512,
                                               guestZramUsedMB: 34, guestZramCompressedMB: 11, isHeadlessMode: false, pressureLevel: .normal))
        model.demoSetPorts([PortForwardRule(hostPort: 5173, guestPort: 5173, purpose: .devServer)])

        model.terminal.append(text: """
        ╭──────────────────────────────────────────╮
        │ ✻ Claude Code                             │
        │   cwd: /workspace/.worktrees/sess-4f2a91c0 │
        ╰──────────────────────────────────────────╯
        > 继续，把主题解析挪到 index.html 的内联脚本里，然后跑一下构建
        ⏺ Read(src/theme/ThemeProvider.tsx)
          ⎿  Read 84 lines
        ⏺ Update(index.html)
          ⎿  Updated index.html with 12 additions
        ⏺ Bash(rm -rf node_modules/.vite && npm run build)
          ⎿  Waiting for approval from MobileCode…
        """)

        let add = diffs.reduce(0) { $0 + $1.additions }, del = diffs.reduce(0) { $0 + $1.deletions }
        model.media.publish(MediaItem(kind: .diff(diffs), title: "\(diffs.count) files changed", subtitle: "+\(add) −\(del)", sessionID: s1.id),
                            autoPresent: false)
        model.media.publish(MediaItem(kind: .webPreview(URL(string: "http://127.0.0.1:5173")!, demoHTML: Self.previewHTML),
                                      title: "localhost:5173", subtitle: "vite dev server", sessionID: nil), autoPresent: false)
    }

    func createSession(title: String, repository: URL, provider: AgentProviderKind, modelID: String?) -> AgentSession {
        counter += 1
        let id = "sess-" + UUID().uuidString.prefix(8).lowercased()
        return session(id, title.isEmpty ? "新会话 \(counter)" : title, repo: repository.lastPathComponent, provider: provider,
                       model: modelID, state: provider == .nativeAPI ? .idle : .active, messages: [], minutesAgo: 0)
    }

    func handoff(session: AgentSession, to provider: AgentProviderKind, model: String?, note: String?) -> AgentSession {
        var s = session
        s.handoffHistory.append(ProviderHandoffRecord(fromProvider: s.activeProvider, toProvider: provider, targetModelID: model,
                                                      reason: note, handoffSummary: "context packet: \(s.messages.count) messages"))
        s.activeProvider = provider
        s.activeModelID = model
        s.runtimeState = provider == .nativeAPI ? .idle : .active
        s.lastActiveAt = Date()
        return s
    }

    func addPort(_ port: UInt16, model: AppModel) {
        let rule = PortForwardRule(hostPort: port, guestPort: port, purpose: .manual)
        model.demoSetPorts(model.portRules + [rule])
        model.media.publish(MediaItem(kind: .webPreview(rule.localURL!, demoHTML: Self.previewHTML),
                                      title: "localhost:\(port)", subtitle: rule.localURL!.absoluteString, sessionID: nil))
    }

    /// Scripted turn: tool calls stream in, then the reply lands and the diff pops up as media.
    func respond(to prompt: String, in session: AgentSession, model: AppModel) {
        let provider = session.activeProvider
        let sid = session.id
        Task { @MainActor in
            var live: [LiveEvent] = []
            let steps: [(String, String)] = [
                ("read_file", "src/App.tsx"),
                ("grep", "\"useTheme\" src/**"),
                ("write_file", "src/components/Header.tsx"),
                ("run_shell", "npm run lint -- --quiet"),
            ]
            for (tool, detail) in steps {
                live.append(LiveEvent(tool: tool, detail: detail, state: .running))
                model.demoSetLive(live, for: sid)
                try? await Task.sleep(for: .milliseconds(650))
                live[live.count - 1].state = .done
                model.demoSetLive(live, for: sid)
            }
            guard var s = model.sessions.first(where: { $0.id == sid }) else { return }
            let now = Date()
            s.messages.append(CanonicalMessage(role: .user, provider: provider, modelID: s.activeModelID, content: prompt, createdAt: now))
            for (tool, detail) in steps {
                s.messages.append(CanonicalMessage(role: .tool, provider: provider, content: detail, toolName: tool, createdAt: now))
            }
            s.messages.append(CanonicalMessage(role: .assistant, provider: provider, modelID: s.activeModelID, content: """
            好的，已按要求修改 `Header.tsx`：

            - 抽出 `useTheme()` 的结果为 `const { mode } = useTheme()`
            - 夜间模式下 logo 使用 `currentColor`，不再闪烁
            - `npm run lint` 通过 ✓

            改动已在右侧 / 卡片中以 diff 形式展示。
            """, createdAt: now))
            s.lastActiveAt = now
            model.demoUpsert(s)
            model.demoFinish(sid)

            let lower = prompt.lowercased()
            await model.refreshDiff(sessionID: sid, autoPresent: true)
            if lower.contains("preview") || prompt.contains("预览") || lower.contains("dev") {
                model.media.publish(MediaItem(kind: .webPreview(URL(string: "http://127.0.0.1:5173")!, demoHTML: Self.previewHTML),
                                              title: "localhost:5173", subtitle: "vite dev server", sessionID: nil))
            }
            if prompt.contains("图") || lower.contains("image") || lower.contains("screenshot") || prompt.contains("截图") {
                if let url = Self.renderDemoImage() {
                    model.media.publish(MediaItem(kind: .image(url), title: "screenshot.png", subtitle: "playwright · 1280×800", sessionID: sid))
                }
            }
            if lower.contains("rm ") || prompt.contains("删除") {
                model.demoAppendApproval(PendingApproval(id: "apr-\(UUID().uuidString.prefix(4))", sessionID: sid, actionType: "shell.exec",
                                                         command: "rm -rf dist/", filePath: nil, cwd: s.guestWorktreePath,
                                                         riskLevel: .critical, riskReasons: ["递归删除构建目录"]))
            }
        }
    }

    // MARK: Fixtures

    lazy var diffs: [FileDiff] = UnifiedDiffParser.parse(Self.patch)

    static let patch = """
    diff --git a/index.html b/index.html
    index 3b18e51..a9c4d21 100644
    --- a/index.html
    +++ b/index.html
    @@ -3,6 +3,15 @@
         <meta charset="UTF-8" />
         <meta name="viewport" content="width=device-width, initial-scale=1.0" />
         <title>MobileCode Web</title>
    +    <script>
    +      (function () {
    +        var saved = localStorage.getItem('theme');
    +        var dark = window.matchMedia('(prefers-color-scheme: dark)').matches;
    +        var mode = saved || (dark ? 'dark' : 'light');
    +        document.documentElement.dataset.theme = mode;
    +        document.documentElement.style.colorScheme = mode;
    +      })();
    +    </script>
       </head>
       <body>
         <div id="root"></div>
    diff --git a/src/theme/ThemeProvider.tsx b/src/theme/ThemeProvider.tsx
    index 81d2f0a..5e0c3b7 100644
    --- a/src/theme/ThemeProvider.tsx
    +++ b/src/theme/ThemeProvider.tsx
    @@ -10,14 +10,10 @@ export function ThemeProvider({ children }: Props) {
    -  const [mode, setMode] = useState<Mode>('light')
    -
    -  useEffect(() => {
    -    const saved = localStorage.getItem('theme') as Mode | null
    -    if (saved) setMode(saved)
    -  }, [])
    +  const [mode, setMode] = useState<Mode>(
    +    () => (document.documentElement.dataset.theme as Mode) ?? 'light'
    +  )

       useEffect(() => {
         localStorage.setItem('theme', mode)
    +    document.documentElement.dataset.theme = mode
       }, [mode])

       return <ThemeContext.Provider value={{ mode, setMode }}>{children}</ThemeContext.Provider>

    """

    static let previewHTML = """
    <!doctype html><html><head><meta name=viewport content="width=device-width,initial-scale=1">
    <style>
    :root{color-scheme:dark}body{margin:0;font:15px -apple-system,system-ui;background:#0f1115;color:#e8e8e8}
    header{display:flex;justify-content:space-between;align-items:center;padding:16px 20px;border-bottom:1px solid #222}
    .logo{font-weight:700;letter-spacing:.5px}.logo span{color:#fab283}
    main{max-width:420px;margin:48px auto;padding:0 20px}
    h1{font-size:28px;margin:0 0 8px}p{color:#9a9a9a;margin:0 0 28px}
    input{width:100%;box-sizing:border-box;padding:12px 14px;margin-bottom:12px;border-radius:8px;border:1px solid #2a2a2a;background:#16181d;color:#eee;font-size:15px}
    button{width:100%;padding:12px;border:0;border-radius:8px;background:#fab283;color:#111;font-weight:600;font-size:15px}
    .tag{font:12px ui-monospace,Menlo;color:#7fd88f}
    </style></head><body>
    <header><div class=logo>mobile<span>code</span>.web</div><div class=tag>● vite dev · :5173</div></header>
    <main><h1>欢迎回来</h1><p>深色模式首帧已不再闪白。</p>
    <input placeholder="邮箱"><input type=password placeholder="密码"><button>登录</button></main>
    </body></html>
    """

    static func renderDemoImage() -> URL? {
        let size = CGSize(width: 1280, height: 800)
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            let cg = ctx.cgContext
            UIColor(red: 0.06, green: 0.07, blue: 0.08, alpha: 1).setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.98, green: 0.70, blue: 0.51, alpha: 1).setFill()
            cg.fill(CGRect(x: 0, y: 0, width: size.width, height: 72))
            let bars: [CGFloat] = [0.35, 0.6, 0.45, 0.8, 0.7, 0.92, 0.55]
            for (i, h) in bars.enumerated() {
                UIColor(red: 0.36, green: 0.61, blue: 0.96, alpha: 0.85).setFill()
                cg.fill(CGRect(x: 140 + CGFloat(i) * 150, y: 720 - h * 560, width: 96, height: h * 560))
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 34, weight: .bold),
                                                        .foregroundColor: UIColor.black]
            ("weekly active sessions" as NSString).draw(at: CGPoint(x: 28, y: 16), withAttributes: attrs)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mobilecode-demo-screenshot.png")
        guard let data = img.pngData(), (try? data.write(to: url)) != nil else { return nil }
        return url
    }
}
