# MobileCode 前端集成与 Swift API 参考文档

本文档面向 SwiftUI 前端开发团队，完整列出 `MobileCodeCore` Swift Package 暴露的所有公开入口、异步状态流（`AsyncStream`）、数据模型、前端代理回调及典型 SwiftUI 接入代码。

---

## 1. 引入方式与核心入口

在 Xcode 项目中添加本地 Swift Package `host/` 并链接产品 `MobileCodeCore`，随后在 App 根状态容器（如 `@Observable` / `ObservableObject`）中持有单一 `MobileCodeEngine` 实例：

```swift
import MobileCodeCore

let docsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!

let processLimitMB = ProcessMemorySnapshot.current().limitMB
let vmConfig = VMConfiguration(
    baseImageURL: Bundle.main.url(forResource: "base-debian-arm64", withExtension: "qcow2")!,
    overlayImageURL: appSupportURL.appendingPathComponent("vm/user-overlay.qcow2"),
    kernelURL: Bundle.main.url(forResource: "Image", withExtension: nil)!,
    workspaceDirectoryURL: docsURL.appendingPathComponent("Workspaces"),
    qmpSocketURL: appSupportURL.appendingPathComponent("vm/qmp.sock"),
    memoryMB: VMConfiguration.recommendedMemoryMB(processLimitMB: processLimitMB), // ≈ (进程上限 − 500 MB) × 0.6，64 MB 对齐，钳位至 384...4096 MB
    vcpuCount: 2,
    tcgTBSizeMB: 64
)

let engine = MobileCodeEngine(
    vmConfig: vmConfig,
    maxActiveHarnesses: HarnessScheduler.defaultMaxActiveHarnesses, // 默认 4；1...8 为有限上限，0 或 >8 为 Unrestricted 不限制
    securityPolicy: .supervised  // 默认逐条审批高危操作
)
```

---

## 2. 前端必须实现的 2 个代理协议

在启动 VM 之前，通过 `await engine.registerFrontendDelegates(...)` 注入：

### 2.1 `FrontendMemorySlimmingDelegate`（退后台 Jetsam 内存瘦身）

```swift
public protocol FrontendMemorySlimmingDelegate: AnyObject, Sendable {
    /// 退后台瞬间释放所有 WKWebView 本地预览实例
    func releaseWebViewPreviews() async
    /// 暂停终端 Metal 渲染管线，切入 Headless QEMU 模式
    func pauseTerminalMetalRendering() async
    /// 回到前台后恢复终端 Metal 渲染与预览能力
    func resumeFrontendRendering() async
}
```

### 2.2 `WebAuthenticationPresenter`（容器内 OAuth 授权桥接）

```swift
public protocol WebAuthenticationPresenter: Sendable {
    /// 拉起 iOS 原生 ASWebAuthenticationSession 并返回回调 URL
    func authenticate(url: URL, callbackScheme: String?) async throws -> URL
}
```

SwiftUI / UIKit 侧推荐实现要点：
- 当 `OAuthInterceptor` 从终端 PTY 捕获到 `https://...redirect_uri=http%3A%2F%2Flocalhost%3A<port>...` 时，框架会自动先添加 Slirp `hostfwd` 规则，再调用 `authenticate(url:callbackScheme:)`。
- 前端仅需在 `@MainActor` 上启动 `ASWebAuthenticationSession(url:callbackURLScheme:completionHandler:)` 并把返回的回调 `URL` 交给 `MobileCodeCore`，框架会自动转发 HTTP 回调进入 Debian 容器并清理临时端口映射。

---

## 3. 生命周期与系统级 API

### 3.1 冷启动与 StikDebug TXM JIT 引导

| 方法 / 流 | 签名与说明 |
| --- | --- |
| `engine.coldStart(skipJITCheck:awaitGuestReady:)` | 返回 `JITActivationState`。若返回 `.needsStikDebugActivation(let url)`，前端应弹窗引导用户点击并调用 `UIApplication.shared.open(url)`，同时调用 `await engine.jitManager.markStikDebugLaunched()`。返回 `.ready` 时 VM 已自动启动完毕。 |
| `engine.jitManager.stateStream()` | `AsyncStream<JITActivationState>`：实时驱动启动页进度条（`.checking` / `.needsStikDebugActivation` / `.awaitingHandshakeReturn` / `.preparingTXMRegion` / `.ready` / `.failed`）。 |
| `engine.vmManager.stateStream()` | `AsyncStream<VMState>`：`.stopped` / `.preparingJIT` / `.booting` / `.running(GuestReadyPayload)` / `.stopping` / `.failed(String)`。 |
| `engine.vmManager.resetSandboxOverlay()` | 一键重置沙盒（重建 `user-overlay.qcow2`），清空容器内登录态与缓存，**完全保留** `Documents/Workspaces` 代码仓库。 |
| `engine.shutdown()` | 优雅关机、停止保活通道、释放 TXM JIT 内存页。 |

### 3.2 App 前后台切换（`scenePhase` 绑定）

```swift
.onChange(of: scenePhase) { _, phase in
    Task {
        switch phase {
        case .background:
            let report = await engine.handleDidEnterBackground()
            // 自动完成: 释放 WKWebView + 暂停 Metal + 开启 Silent PCM & 3km 定位保活 + 开启审批本地推送
        case .active:
            let report = await engine.handleWillEnterForeground()
            // 自动完成: 恢复渲染 + 关闭保活 + 若正在等待 StikDebug 返回则自动复检 CS_DEBUGGED
        default:
            break
        }
    }
}
```

### 3.3 实时遥测与后台保活状态流

| 接口 | 返回类型 | 用途 |
| --- | --- | --- |
| `engine.memoryManager.reportStream()` | `AsyncStream<MemoryStatusReport>` | 展示宿主 `hostFootprintMB` / `hostAvailableMB`、VM `guestUsedMB`/`guestTotalMB`、`guestZramUsedMB`/`guestZramCompressedMB`、`isHeadlessMode`、`pressureLevel`（`.normal`/`.elevated`/`.critical`）。 |
| `engine.keepAliveManager.statusStream()` | `AsyncStream<KeepAliveStatus>` | 展示后台保活状态（`audioActive`, `audioInterrupted`, `locationFallbackActive`, `isProtected`）。 |
| `engine.vmManager.portForwarder.activeRules()` | `[PortForwardRule]` | 获取当前活跃的本地开发服务器转发列表（例如容器内 `:3000` -> `rule.localURL` = `http://127.0.0.1:3000`），供前端 `WKWebView` 一键预览。 |
| `engine.vmManager.portForwarder.forward(guestPort:preferredHostPort:purpose:)` | `PortForwardRule` | 手动添加端口映射规则。 |

---

## 4. Layer 4 控制面与会话编排 API

全部通过 `engine.controlPlane`（`AgentControlPlane` Actor）调用：

### 4.1 会话管理与跨 LLM 无缝移交

| 方法 | 参数与返回值 | 说明 |
| --- | --- | --- |
| `createSession(title:repositoryHostURL:provider:modelID:reasoningEffort:useIsolatedWorktree:)` | 返回 `AgentSession` | 自动在 `Documents/Workspaces/.worktrees/` 创建独立 Git Worktree 与分支 `mobilecode/<sessionID>`，映射至 Guest `/workspace/.worktrees/...`。 |
| `activateSession(_:launchArgs:env:rows:cols:)` | 返回更新后的 `AgentSession` | 唤醒或启动目标 CLI。若活跃重型 CLI 数超过 `maxActiveHarnesses`，自动 `SIGSTOP` 冻结最早活跃的旧会话并发送 `.harnessEvicted` 事件。 |
| `sendUserPrompt(_:to:nativeConfigOverride:)` | 返回更新后的 `AgentSession` | 若当前 Provider 为 `.nativeAPI`，执行零容器开销 Swift 工具循环；若为官方 CLI，记录规范历史，必要时先 `process.switch_pty` 到该会话，写入文本后间隔 120 ms 再发送 `\r` 提交。 |
| `updateModelSettings(_:modelID:reasoningEffort:)` | 返回更新后的 `AgentSession` | 修改会话模型与思考强度；CLI 正在运行时结束旧进程并以新参数重启。 |
| `handoffSession(_:to:targetModelID:note:rows:cols:)` | 返回 `(AgentSession, HandoffContextPacket)` | **核心跨模型无缝移交**：在**同一会话、同一 Git Worktree** 下从 Provider A（如 OpenAI Codex）切换至 Provider B（如 Anthropic Claude Code 或 Gemini/OpenCode 或 Swift Native API），自动生成 Diff 摘要与历史上下文文件 `.mobilecode-handoff.md` 并重启目标引擎。 |
| `closeSession(_:removeWorktree:)` | `Void` | 结束进程并按需清理 Git Worktree。 |
| `allSessions()` / `session(id:)` | `[AgentSession]` / `AgentSession?` | 查询所有会话及状态。 |
| `eventStream()` | `AsyncStream<ControlPlaneEvent>` | 订阅会话增删改、进程冻结驱逐、跨模型移交、Native Agent 流式工具事件。 |

### 4.2 终端 PTY 双向数据流（供前端终端模拟器绑定）

| 方法 | 说明 |
| --- | --- |
| `await engine.ptyOutputStream()` | 返回 `AsyncStream<Data>`，直接喂给 SwiftTerm / 自研 Metal 终端视图。 |
| `try await engine.sendTerminalInput(data)` | 将键盘/粘贴字节写入当前聚焦会话的 PTY（Channel 0）。 |
| `await engine.setTerminalSize(rows:cols:)` | 报告终端模拟器网格尺寸；当前连接 Channel 0 的 PTY 和之后新启动的进程都会跟随（`mc-login-*` 除外）。前端 SwiftTerm 的 `sizeChanged` 回调直接调用它。 |
| `try await engine.controlPlane.resizePTY(sessionID:rows:cols:)` | 对指定会话的 PTY 设置行列数（触发 Linux `TIOCSWINSZ`）。 |

### 4.2.1 模型与思考强度

`AgentSession.activeModelID` / `reasoningEffort` 为 nil 时使用 CLI 默认值。启动参数统一由
`AgentProviderKind.modelArgs(model:effort:)` 生成（`supportedEfforts` 列出可选强度，`supportsModelFlag` 表示是否接受模型参数）：

| Provider | 生成的参数 |
| --- | --- |
| `.claudeCode` | `--model <m> --effort <low…max>` |
| `.codex` | `-m <m> -c model_reasoning_effort="<minimal…xhigh>"` |
| `.antigravity` | `--model <m> --effort <low…max>` |
| `.openCode` | `--model <provider/model>` |

### 4.2.2 Harness 管理（`engine.harnesses`，`HarnessManager` Actor）

| 方法 | 说明 |
| --- | --- |
| `events()` | `AsyncStream<HarnessEvent>`：`.status`、`.login`、`.operationFinished`、`.openURLRequest`；订阅时先推送当前全部状态。 |
| `refresh(_:)` / `status(for:)` | 检查安装版本与登录状态。 |
| `install(_:)` / `uninstall(_:)` | 在 PTY `mc-install-<kind>` 中运行安装脚本，结束后自动刷新。 |
| `startLogin(_:method:)` / `submitLoginInput(_:)` / `cancelLogin(failure:)` / `clearLogin()` | 在 PTY `mc-login-<kind>` 中运行登录命令，收集授权链接与设备码；检测到已登录即报告成功，延迟（agy 20 s，其他 4 s）后结束仍在运行的登录进程。 |
| `setAPIKey(_:for:)` / `logout(_:)` | API Key 存钥匙串并在启动 CLI 时注入环境变量。 |

### 4.2.3 诊断日志

`engine.diagnostics`（`DiagnosticLog?`，需 `VMConfiguration.logDirectoryURL`）写入 `<logDir>/harness.log`：
去 ANSI 的 PTY 输出、`process.exited` / `guest.open_url`、harness 事件；2 MB 轮转。

### 4.3 原生 Diff 审阅器接口（零拷贝直读）

```swift
let diffs: [FileDiff] = try await engine.controlPlane.diffForSession(session.id)
```

`FileDiff` 结构：
- `displayPath: String` / `oldPath: String` / `newPath: String`
- `status: FileChangeStatus`（`.added` / `.modified` / `.deleted` / `.renamed`）
- `additions: Int` / `deletions: Int`
- `hunks: [DiffHunk]` -> 每个 Hunk 包含 `header`, `oldStart`, `newStart`, `lines: [DiffLine]`（带 `kind: .context/.addition/.deletion`, `oldLineNumber`, `newLineNumber`, `content`）。

### 4.4 限定进程并发数设置与内存预警 UI 接口

前端“设置 -> 最大并发活跃 CLI 数量”滑块/步进器应直接绑定以下接口，以在 UI 上明确告知预计内存占用并在上限过大时展示警告：

```swift
// 预览用户调整为 limit 时的内存预算评估（不立即修改生效值）
let preview: MemoryBudgetAssessment = await engine.controlPlane.scheduler.assessMemoryBudget(forLimit: proposedLimit)

// 确认保存新上限（若调低上限会自动按 LRU 冻结超出进程）
let applied: MemoryBudgetAssessment = await engine.controlPlane.scheduler.updateMaxActiveHarnesses(proposedLimit)
```

`MemoryBudgetAssessment` 字段：
- `maxActiveHarnesses: Int`（当前或拟设上限，默认 `4`；`1...8` 为有限上限，`0` 表示 `Unrestricted` 不限制，`isUnrestricted` 便捷属性）
- `currentActiveCount: Int` / `currentFrozenCount: Int`
- `vmMemoryLimitMB: Int`（动态初始化 `384–4096`，公式 `≈ (进程上限 − 500 MB) × 0.6`） / `zramCapacityMB: Int`（50% VM RAM）
- `estimatedBaseOSMB: Int`（~45 MB）
- `estimatedActiveHarnessesMB: Int`（当前活跃重型 CLI 估算）
- `estimatedPeakTotalMB: Int`（按上限满载的最坏内存峰值估算）
- `warningLevel: MemoryBudgetWarningLevel`（`.safe` / `.caution` / `.danger`）
- `warningMessage: String?`（非 `.safe` 时给出可直接展示在 UI Alert/Banner 上的明确中文/英文风险提示）

### 4.5 高危操作审批网关接口

```swift
// 1. 切换安全级别（.supervised / .balanced / .autoAccept）
await engine.controlPlane.approvals.setPolicy(.supervised)

// 2. 订阅待审批队列（用于驱动 SwiftUI 底部审批弹窗卡片）
for await pendingList in await engine.controlPlane.approvals.pendingApprovalsStream() {
    // pendingList: [PendingApproval]
    // 每项包含 id, sessionID, actionType, command, filePath, riskLevel (.low/.medium/.high/.critical), riskReasons
}

// 3. 用户点击“允许”或“拒绝”（同样可由 UNUserNotificationCenter 后台快捷操作调用）
await engine.controlPlane.approvals.resolve(
    requestID: item.id,
    approved: true,
    reason: "User approved"
)
```

### 4.6 零容器开销 Swift Native API 配置

```swift
// 支持 OpenRouter / DeepSeek / Gemini OpenAI 兼容接口 / 自定义端侧 MLX Transport
await engine.controlPlane.setDefaultNativeConfig(
    NativeAgentConfig(
        backend: .openRouter,
        endpointURL: URL(string: "https://openrouter.ai/api/v1/chat/completions")!,
        apiKey: userKeychainAPIKey,
        modelID: "deepseek/deepseek-chat",
        maxIterations: 12
    )
)
```

若需接入端侧 MLX Swift 模型，只需实现 `NativeLLMTransport` 协议并在构造 `MobileCodeEngine(nativeLLMTransport:)` 时传入，即可复用整套零拷贝文件工具、Channel 1 `exec.run` 沙盒执行及审批网关。

---

## 5. 音频中断通知接线提示（iOS AppDelegate / SceneDelegate）

前端宿主 App 应在启动时注册 `AVAudioSession.interruptionNotification` 并转发给 `engine.keepAliveManager`：

```swift
#if os(iOS)
NotificationCenter.default.addObserver(
    forName: AVAudioSession.interruptionNotification,
    object: nil,
    queue: .main
) { note in
    guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
    Task {
        switch type {
        case .began:
            await engine.keepAliveManager.handleAudioInterruptionBegan()
        case .ended:
            await engine.keepAliveManager.handleAudioInterruptionEnded()
        @unknown default:
            break
        }
    }
}
#endif
```
