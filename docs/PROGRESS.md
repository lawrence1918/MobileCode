# MobileCode 开发进展

> 更新时间：2026-12-02。本文记录到目前为止已经完成的工作、真机验证情况、各问题的根因与修复、已知限制和下一步。
> 架构设计见 [ARCHITECTURE.md](ARCHITECTURE.md)，协议见 [PROTOCOL_SPEC.md](PROTOCOL_SPEC.md)，
> Swift API 见 [FRONTEND_API.md](FRONTEND_API.md)，构建部署见 [BUILD_AND_DEPLOYMENT.md](BUILD_AND_DEPLOYMENT.md)，
> 前端与真机操作细节见 [app/README.md](../app/README.md)。

---

## 1. 总览

| 模块 | 状态 | 说明 |
|---|---|---|
| SwiftUI 前端（opencode 风格） | ✅ 完成 | 自适应布局（700pt 阈值）、5 套内置皮肤 + 自定义/导入 opencode 主题、媒体卡片/右半屏面板 |
| Increased Memory Limit | ✅ 完成 | 通过 GetMoreRam 在 App ID 上开启，iPhone Air 可用内存 ≈6143 MB，iPad Air M3 ≈8191 MB |
| 真实 QEMU + Debian VM | ✅ 真机启动 | UTM QEMU 10（iOS 版）进程内 `dlopen`；iOS 26 TXM JIT 走 `brk #0x69`；客体内核到 PID 1 就绪 269 ms |
| Go PID 1（`mobilecode-init`） | ✅ 完成 | JSON-RPC（ch1）、PTY 路由（ch0）、zram、9p、端口遥测、loopfwd 中继、浏览器代理 |
| Harness 安装与登录 | ✅ 完成 | claude / codex / agy / dsh / opencode，设置 → Agent Harness |
| 新建会话 / 仓库 | ✅ 完成 | App 内建仓库；iOS 上无 libgit2 时改由虚拟机里的 git 执行 |
| 终端 | ✅ 本轮重做 | SwiftTerm 完整 xterm 模拟，全屏 TUI 可用 |
| 模型与思考强度 | ✅ 本轮新增 | 新建会话可选，已有会话可改 |
| 诊断日志 | ✅ 本轮新增 | `Application Support/vm/harness.log` |
| 已装设备 | iPhone Air、iPad Air M3 | 均为本轮最新构建 |

测试：host Swift 测试 27 个全部通过（`cd host && swift test`）；Go 测试全部通过（`cd guest/pid1 && go test ./...`）；
iOS 真机构建 `BUILD SUCCEEDED`。

---

## 2. 里程碑记录

### 2.1 前端 UI
- opencode 风格的 SwiftUI 前端：会话栏、对话、输入框、命令面板、设置、皮肤编辑器（`app/MobileCodeUI`）。
- 布局只由窗口宽度决定，iPad 分屏 / 台前调度 / iPhone Duo 折叠展开自动切换，媒体随之迁移。
- 未打包镜像与内核时以演示模式运行；`-MCAutoplay` 参数可做无触控 UI 验证。

### 2.2 内存上限
- 免费 Personal Team 签名的 App ID `com.gcr8f42zh4.mobilecode` 已通过 GetMoreRam 开启
  `com.apple.developer.kernel.increased-memory-limit`，target 使用 `app/MobileCode.entitlements`。
- 描述文件 7 天过期，需要重新构建安装；换 Bundle ID 需重做 GetMoreRam。

### 2.3 真实虚拟机
- QEMU：UTM 预编译 iOS 版（10.0.12 utm-edition），`CQEMUBridge` 运行时 `dlopen`，独立线程跑主循环。
  QEMU 全局状态只能初始化一次，VM 停止后需重启 App。
- JIT：必须 `split-wx=on`。脱离 Mac 时在 StikDebug 选择 UTM（`brk #0x69`）脚本；
  开发时可用 `scripts/run-device-jit.sh <UDID>`（lldb 逐页准备 64 MB，约 65 秒）。
- 镜像：`dist/base-debian-arm64.qcow2`（约 162 MB，不再预装任何 agent CLI）+ `user-overlay.qcow2`。
- overlay 的 backing file 用相对名指向每次启动刷新的符号链接（iOS 每次安装会改变容器路径）。
- **基础镜像指纹**：`user-overlay.qcow2.base-id` 记录基础镜像的大小 + 首尾各 8 MB 的 SHA256。
  基础镜像变化时自动重建 overlay（修复过旧 overlay 叠在新镜像上导致的内核 panic
  “EXT4-fs (vda): get root inode failed”）。代价是 overlay 内已装的 CLI 和登录态会丢失，
  **因此改动 `guest/` 下的镜像或 PID 1 要谨慎**。

### 2.4 Harness 安装与登录
| harness | 安装 | 登录 |
|---|---|---|
| claude | `npm i -g @anthropic-ai/claude-code` | `claude auth login --claudeai/--console`（粘贴授权码）或 `ANTHROPIC_API_KEY` |
| codex | `npm i -g @openai/codex` | `codex login`（回调 127.0.0.1:1455）、`--device-auth` 设备码，或 API Key |
| agy（Antigravity） | 官方 `install.sh` → `~/.local/bin/agy` | 首次运行 `agy` 用 Google 账号登录 |
| dsh（DeepSeek Harness） | 官方预编译 Node 24（`v24.23.0` linux-arm64）+ `@deepseek-ai/dsh@latest --ignore-scripts`（免编译） | `DEEPSEEK_API_KEY`；ACP 默认 `dsh --profile acp`，也可 `dsh web` 在媒体面板打开 `localhost:3080` |
| opencode | `npm i -g opencode-ai` | `opencode auth login` |

实现要点：
- 安装、登录都跑在虚拟机 PTY 中，完成由 `process.exited` 通知，状态检查走 `exec.run`。
- PID 1 的 **browsershim** 提供 `mobilecode-open`（以及 `xdg-open`、`x-www-browser`、`www-browser`、
  `sensible-browser` 别名），`$BROWSER` 指向它；链接写入 `/run/mobilecode/open-url`，PID 1 每 500 ms
  读取一次并发 `guest.open_url` 通知，App 用 `ASWebAuthenticationSession` 打开。登录全程由用户本人完成。
- PID 1 的 **loopfwd** 把只监听回环地址的端口中继到 10.0.2.15，让 Slirp `hostfwd` 能到达
  OAuth 回调服务器、`dsh web` 和各种 dev server。
- API Key 存 iOS 钥匙串（service `mobilecode.harness`），启动 CLI 时作为环境变量注入。

### 2.5 新建会话按钮始终灰色（已修复）
根因有三：Workspaces 里没有仓库；默认选中的 claude 未安装；iOS 上没有链接 libgit2，无法建 worktree。
修复：
- 新建会话页可直接创建仓库（名称校验 `^[A-Za-z0-9._\-\p{Han}]+$`），并提示可在「文件」App 放入已有仓库。
- 默认 agent 选第一个已安装的 CLI，否则回落到 Debian Shell；按钮不可用时显示原因。
- `GuestGitBackend`：iOS 上在虚拟机里对 9p 共享目录（`/workspace`）执行 git，路径用环境变量
  `MC_REPO` / `MC_WT` / `MC_BRANCH` 传入；diff 用 `git diff HEAD` 加 `--no-index` 覆盖未跟踪文件。
- iPhone 上已验证：`Test` 仓库及其 worktree 创建成功。

---

## 3. 本轮：agy 无法使用 + 模型/思考强度不可选

### 3.1 诊断（来自 iPhone 上的 overlay）
- agy 二进制（267 MB）已安装在 `/root/.local/bin/agy`。
- OAuth token 已写入 `~/.gemini/antigravity-cli/antigravity-oauth-token`，日志在 11:08:23 记录登录成功。
- `crashes/` 中有一次 nil 指针 panic：发生在登录成功后，App 发 SIGTERM 结束登录进程时。
- 之后 agy 再没有在会话里成功运行过。

### 3.2 根因与修复

| 问题 | 根因 | 修复 |
|---|---|---|
| agy 在会话里无法操作 | 旧终端只是把 PTY 输出拼成文本行（去掉 ANSI），全屏 TUI 的光标定位、备用屏幕都无法呈现，按键也不对 | 换成 **SwiftTerm** 完整 xterm 模拟器 |
| 登录后 agy 崩溃 | token 文件出现后约 3 秒就 SIGTERM，agy 仍在做登录后的初始化 | 先报告登录成功，**延迟**再结束登录进程：agy（Google 账号）20 秒，其他 4 秒；若期间同 id 的新登录已开始则不动它 |
| 输入框发出的提示词不被提交 | 以 `\n` 结尾，而 raw 模式的 TUI 把回车识别为 `\r`；文本和回车同一次到达还会被当成粘贴 | 先写文本，停 120 ms，再单独发送 `\r`；发送前若 Channel 0 被登录/安装 PTY 占用，先 `process.switch_pty` 切回该会话 |
| 选不了模型和思考强度 | 新建会话只在有建议列表时显示模型框，没有思考强度；模型也没有传进启动参数 | 新增 `reasoningEffort`，统一由 `activateSession` 生成 CLI 参数；新建会话和已有会话都可设置 |

### 3.3 终端（SwiftTerm）
- 依赖：`https://github.com/migueldeicaza/SwiftTerm` **固定 v1.11.2**。
  - ≥ v1.12 带 Metal 着色器，需要本机安装 Metal Toolchain（`xcodebuild -downloadComponent MetalToolchain`）。
  - v1.99.x 带构建插件 `SwiftTermBuildInfoPlugin`，Xcode 要求手动信任插件，否则构建失败。
  - 升级前需解决上述两点；`app/MobileCode.xcodeproj/.../Package.resolved` 要与 `app/MobileCodeUI/Package.resolved` 一致。
- `Media/GuestTerminal.swift`：
  - `GuestTerminal` 持有**唯一一个**长期存在的 `TerminalView`，即使面板没打开也持续喂入 PTY 数据，保证 TUI 屏幕状态正确。
  - 键盘输入 → `engine.sendTerminalInput`；网格尺寸变化 → `engine.setTerminalSize`；点击链接 → 系统认证浏览器。
  - `GuestTerminalHostView`：面板、全屏、卡片等多个宿主共用这一个视图，最后出现在窗口里的宿主持有它，消失时交还给上一个。
  - 字体、前景/背景、光标、选区颜色跟随当前皮肤。
- `TerminalMediaView`：SwiftTerm 视图 + 工具栏（键盘开关、esc、tab、^C、^D、方向键、⏎、粘贴、清屏）。
  SwiftTerm 自带的键盘附件栏也可用。
- `TerminalBuffer`（纯文本行）保留，仅用于 harness 详情页的输出尾部。
- PTY 尺寸（`VirtioSerialBus`）：
  - 跟踪当前连接 Channel 0 的会话 `activePTYSessionID`（来自 `process.spawn` 的 `attach_pty`、`process.switch_pty`、`process.exited`）。
  - `setTerminalSize(rows:cols:)` 记录终端尺寸并对当前 PTY 发 `process.resize_pty`；新 spawn 的进程直接用该尺寸启动；切换 PTY 后补发一次。
  - `mc-login-*` 登录 PTY 不跟随，固定 200 列，避免 CLI 把授权 URL 硬折行导致扫描不到完整链接。

### 3.4 模型与思考强度
- `AgentSession.reasoningEffort: String?`（Codable，旧数据缺字段时为 nil）。
- `AgentProviderKind.supportedEfforts` / `supportsModelFlag` / `modelArgs(model:effort:)`：

  | CLI | 模型参数 | 思考强度参数 | 强度取值 |
  |---|---|---|---|
  | claude | `--model <m>` | `--effort <e>` | low / medium / high / xhigh / max |
  | codex | `-m <m>` | `-c model_reasoning_effort="<e>"` | minimal / low / medium / high / xhigh |
  | agy | `--model "<m>"` | `--effort <e>` | low / medium / high / xhigh / max |
  | opencode | `--model <provider/model>` | — | — |

  空字符串和不在列表里的强度会被丢弃（即 CLI 默认）。
- 参数只由 `AgentControlPlane.activateSession` 生成；`ProviderHandoffCoordinator.launchSpec` 不再带模型参数（避免重复），
  claude 仍带 `--append-system-prompt` 指向移交上下文文件。移交到不支持原强度的 CLI 时强度清空。
- `AgentControlPlane.updateModelSettings(_:modelID:reasoningEffort:)`：更新会话；若 CLI 正在运行则结束旧进程，
  重试启动新进程（最多约 5 秒，中途升级为 SIGKILL）。`handleProcessExited` 会忽略 pid 不匹配的迟到退出通知，
  避免把新进程误标为已退出。
- UI：
  - 新建会话页：`ModelEffortSection`（模型输入框，留空 = CLI 默认，附建议菜单；「思考强度」选择器）。
  - 已有会话：输入框下方的 agent 标签变成菜单（「模型与思考强度」「移交给其他 agent」），侧栏长按菜单也有入口，
    打开 `SessionModelSheet`，应用时会重启 CLI 进程（worktree 不受影响，CLI 内对话上下文丢失）。
  - 也可在终端里直接用各 CLI 的 `/model`、`/effort`。
  - 建议模型：claude `opus / sonnet / haiku / claude-opus-5-5 / claude-sonnet-5-5 / claude-haiku-5-5`；
    agy `Gemini 4 Neon / Hydrogen / Carbon / Argon、Gemini 3.8 Flash、Gemini 3.1 Pro`；codex、opencode 沿用原列表。

### 3.5 诊断日志
- `Harness/DiagnosticLog.swift`：写入 `Application Support/vm/harness.log`，超过 2 MB 轮转为 `harness.log.1`。
- 记录：去 ANSI 的 PTY 输出（带时间戳）、`process.exited` / `guest.open_url` 通知、harness 状态与登录阶段、安装/卸载结果。
- 日志只保存在设备上，可能包含账号信息与授权链接，分享前注意脱敏。
- 拉取：

```bash
xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer --domain-identifier com.gcr8f42zh4.mobilecode --source "Library/Application Support/vm/harness.log" --destination harness.log
```

---

## 4. 本轮：ACP 协议驱动 Agent + iPhone 会话创建修复

### 4.1 iPhone 无法创建会话根因与修复
- **日志诊断**：从 iPhone 拉取 `harness.log` 与 `Documents/Workspaces` 发现：`Test`、`Test2` 仓库与 `.worktrees/Test-sess-*` 均已成功创建，但 `agy --version` 在 56 ms 内空输出退出（管道 `| head -1` 掩盖了非零退出码，误判为 `installed(version: "installed")`）；随后 `process.spawn` 启动失败无 PTY 输出与 `process.exited`，而 `VirtioSerialError` 未实现 `LocalizedError`，导致弹窗自动关闭且未显示具体原因，同时在 `harness.log` 无错误记录。
- **额外发现**：`codex login status 2>&1 | tail -1` 同样因管道掩盖退出码，iPad 上未登录时被误判为 `loggedIn("Not logged in")`。
- **修复**：
  - `VirtioSerialError` / `ControlPlaneError` / `ACPClientError` 全部实现 `LocalizedError`，暴露底层 RPC 与 stderr 详情。
  - `HarnessCatalog` 修复 `agy` 版本检测（先捕获退出码，损坏/不可执行返回退出码 42 → UI 标记 `.failed` 并引导重装）及 `codex` 登录状态退出码检测。
  - `GitWorktreeManager` 与 `GuestGitBackend` 统一使用 `resolvingSymlinksInPath().standardizedFileURL` 避免 `/var` 与 `/private/var` 路径不匹配。
  - `AppModel.createSession` 失败时自动回滚空会话与 worktree，将详细错误写入 `harness.log` 并在 `NewSessionSheet` 内直接展示（不再静默关闭），且动态响应 `repositories` 与 `harnessStatus` 刷新。

### 4.2 参考 t3code 的 ACP（Agent Client Protocol）驱动架构
- **零基础镜像重建的客体 ACP 桥接**（`host/Sources/MobileCodeCore/ACP/ACPGuestBridge.swift`）：
  - 利用基础镜像内置的 Node.js 22，在客体 `/run/mobilecode-acp-bridge.mjs` 运行零依赖 TCP→stdio NDJSON 桥接守护进程（端口 `47200`，经 Slirp `hostfwd` + 随机共享 token 鉴权，`PortForwardPurpose.acpBridge` 不弹出预览卡片）。不修改 `guest/` 与基础镜像，保留两台设备已装 CLI 与登录态。
  - 按 `pingdotgg/t3code` 方式统一驱动全部 5 个 Agent：
    - `antigravity`：`agy acp`（注入 `AGY_ACP_FORCE_FILE_STORAGE=1`、`AGY_CLI_DISABLE_AUTO_UPDATE=true`、`SSH_CONNECTION`，初始化后主动 `authenticate("oauth-personal")`）。
    - `opencode`：`opencode acp`。
    - `dsh`：`dsh --profile acp`。
    - `claude`：优先 `claude-agent-acp`，未安装时自动以内置适配器桥接 `claude -p --output-format stream-json --input-format stream-json --verbose --include-partial-messages --permission-prompt-tool stdio`。
    - `codex`：优先 `codex-acp`，未安装时自动以内置适配器桥接 `codex app-server`。
- **宿主 Swift ACP 客户端**（`ACPTypes.swift`、`ACPSessionClient.swift`、`ACPSessionManager.swift`）：
  - 实现 `initialize`（v2 优先、自动回退 v1）、`authenticate`、`session/new`、`session/prompt`、`session/cancel`、`session/set_config_option` / `session/set_model`、`session/update` 解析与 `session/request_permission`（直连 `ApprovalGateway`）。
  - 接入 `HarnessScheduler`（支持 `SIGSTOP`/`SIGCONT`/`SIGTERM`/`SIGKILL` 进程组调度与内存上限管控）及 `AgentControlPlane`（支持跨模型移交与实时模型切换）。
- **聊天窗口直接展示**（`AppModel.swift`、`TranscriptView.swift`、`SessionSheets.swift`）：
  - ACP 会话不再依赖终端交互，流式 Markdown 回答（`agent_message_chunk`）、可折叠思考过程（`agent_thought_chunk`）、工具调用进度（`tool_call` / `tool_call_update`）、任务计划（`plan`）与权限审批卡片（`session/request_permission`）全部直接在聊天窗口内实时展示。

测试：`cd host && swift test` 30 个测试全部通过（含真实 Node.js ACP 桥接 TCP 端到端测试）；iOS 真机构建 `BUILD SUCCEEDED` 并已安装至 iPhone Air 与 iPad Air M3。

### 4.3 Antigravity (`agy`) 重装修复与 `dsh` 预编译免编译安装（2026-12-02 续）
- **iPhone `agy` 安装程序无法覆盖/修复的根因与修复**：
  - 真机 `harness.log` 显示 `agy` 报 `timeout: failed to run command 'agy': Permission denied`；每次点“安装 agy”时，官方 `https://antigravity.google/cli/install.sh` 检查到 `/root/.local/bin/agy` 已存在便直接打印 `Notice: 'agy' is already installed` 并 `exit 0` 跳过，且 `HarnessManager` 仅凭退出码 0 误报安装成功。
  - [HarnessCatalog.swift](../host/Sources/MobileCodeCore/Harness/HarnessCatalog.swift)：`antigravity.installScript` 在执行官方脚本前将旧 `~/.local/bin/agy` 移走备份（失败且旧文件可执行时自动恢复），安装后强制 `chmod 755` 并校验 `agy --version`；`versionScript` 检测到缺少 `+x` 时自动尝试 `chmod 755` 自愈，仍不可执行则返回退出码 `42`。
  - [HarnessManager.swift](../host/Sources/MobileCodeCore/Harness/HarnessManager.swift)：`runScriptOperation` 结合 `refresh` 后状态判定 `ok`，避免安装脚本退出 0 但二进制损坏时误报绿成功。
  - [HarnessViews.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/HarnessViews.swift)：`.failed` 状态提供“重新安装”与“卸载”双按钮，并保留“安装输出”终端日志以便排错。
- **`dsh`（DeepSeek Harness）改用预编译方案（免 `build-essential` 与 C++ 编译）**：
  - 审计 `@deepseek-ai/dsh@0.2.2-rc.5` 全部 668 个依赖确认：所有 `linux-arm64` 原生模块（`node-pty/prebuilds/linux-arm64/pty.node`、`@deepseek-ai/node-addon-system-linux-arm64`、`@koromix/koffi-linux-arm64`、`node-addon-require-builtin-linux-arm64-gnu`、`sherpa-onnx-linux-arm64`）均已内置 GLIBC 2.17/2.28 预编译 `.node`，完全不需要安装 `build-essential` 或本地编译；而社区 `dsh-io/dsh-arm64` 仅停留在 `v0.1.0-rc.6`（不含 `--profile acp`）。
  - 同时发现 `@deepseek-ai/dsh@0.2.2-rc.5` 使用 `import.meta.main`（需 Node `>= 24.9.0`，基础镜像内置为 Node 22）。
  - [HarnessCatalog.swift](../host/Sources/MobileCodeCore/Harness/HarnessCatalog.swift)：`deepSeek.installScript` 改为自动下载并 SHA-256 校验官方预编译 `node-v24.23.0-linux-arm64.tar.gz` 至 `~/.local/dsh-node`，再以 `NODE_OPTIONS="--max-old-space-size=384"` + `--ignore-scripts --omit=dev --maxsockets=6` 安装 `@deepseek-ai/dsh@latest` 至 `~/.local/dsh-app`，清理非 Linux ARM64 预编译文件与 `.map` 源码映射，并写入 `~/.local/bin/dsh` 启动器（验证 `dsh --version`）。
- **64 MB `/tmp` tmpfs 导致 `ENOSPC` 与 `^has_journal` 未落盘修复**：
  - 客体 PID 1 将 `/tmp` 挂载为 64 MB `tmpfs`（`guest/pid1/internal/sysinit/sysinit_linux.go:107`），导致 `agy` 跨文件系统备份到 `/tmp` 与 `dsh` 将 npm 缓存写入 `/tmp` 时均触发 `No space left on device`。
  - 在 `HarnessCatalog.prologue` 中统一设置 `export TMPDIR="$HOME/.cache/mc-tmp"`（落盘至真实 ext4 根分区，避开 64 MB `/tmp`），`agy` 备份改为同目录原子重命名 `$HOME/.local/bin/.agy.bak.$$`，并为所有安装/卸载脚本末尾加上 `sync`（配合无日志 ext4 防止 App 重启后新装文件 `Input/output error`）。
- **`dsh` 离线预编译压缩包制作脚本 + 文件管理器导入安装**：
  - 实测 512 MB RAM 虚拟机跑 `npm install @deepseek-ai/dsh`（671 包）会在尾声触发 Linux OOM Killer（exit 137）。
  - 新增 [build-dsh-bundle.sh](../scripts/build-dsh-bundle.sh)：在 Mac/Linux 上原生构建包含官方预编译 Node `v24.23.0`（`linux-arm64`）与 4 个 `linux-arm64` 原生 `.node` 的瘦身版单包 `dist/dsh-bundle/dsh-linux-arm64-0.2.2-rc.5.tar.gz`（120 MB，`node_modules` 从 1.2G 瘦身至 426M，经实测 `--version` 与 `--profile acp` 握手零报错）。
  - [HarnessCatalog.swift](../host/Sources/MobileCodeCore/Harness/HarnessCatalog.swift)、[HarnessManager.swift](../host/Sources/MobileCodeCore/Harness/HarnessManager.swift)、[MobileCodeEngine.swift](../host/Sources/MobileCodeCore/Facade/MobileCodeEngine.swift)、[AppModel.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Models/AppModel.swift)、[HarnessViews.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/HarnessViews.swift)：新增 `dsh`「从文件管理器导入压缩包 (.tar.gz)」按钮，经由 Virtio-9P `/workspace/.mc-imports/` 传入虚拟机直接 `tar -xzf` 解压安装并校验 `dsh --version`（内存仅 ~5 MB、耗时约 30 秒、零 OOM）。
- **参考 `t3code` 的实时权限系统 + `dsh` 模型/推理强度支持**：
  - [ApprovalGateway.swift](../host/Sources/MobileCodeCore/ControlPlane/ApprovalGateway.swift)、[ControlPlaneModels.swift](../host/Sources/MobileCodeCore/ControlPlane/ControlPlaneModels.swift)：新增 4 级 t3code 权限模式 `AgentRuntimeMode`（`approval-required` 受控审批 / `auto-accept-edits` 自动编辑 / `auto` 智能审批 / `full-access` 完全访问），支持全局默认与按会话独立覆盖、工作区路径边界校验及 `rememberForSession`（本会话始终允许）。
  - [ACPSessionClient.swift](../host/Sources/MobileCodeCore/ACP/ACPSessionClient.swift)、[ACPSessionManager.swift](../host/Sources/MobileCodeCore/ACP/ACPSessionManager.swift)、[AgentControlPlane.swift](../host/Sources/MobileCodeCore/ControlPlane/AgentControlPlane.swift)：`evaluatePermission` 按会话当前 `runtimeMode` 实时判定（只读自动放行、编辑工作区校验、会话级授权返回 `allow_always`），Antigravity 支持实时推送 `session/set_mode`；无需重启 CLI 即刻生效。
  - `dsh` 模型与思考强度：`AgentProviderKind.deepSeekHarness` 开启 `supportsModelFlag` 与 `supportedEfforts = ["off", "low", "high", "max"]`，补全建议模型（`deepseek-v4-pro` / `deepseek-flash` / `deepseek-reasoner` / `deepseek-chat`）并自动读取 ACP 实时 `configOptions`（`model` 与 `reasoning_effort`）。
  - [Composer.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/Composer.swift)、[SessionSheets.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/SessionSheets.swift)、[SettingsView.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/SettingsView.swift)、[TranscriptView.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/TranscriptView.swift)：聊天输入框底部新增实时权限切换芯片与 `/permissions` 命令；新建会话页、模型设置页与系统设置页均接入 4 级权限选择器；审批卡片升级为「允许一次 / 本会话允许 / 拒绝」。
- 测试：`cd host && swift test` **35 / 35** 通过；`xcodebuild` 真机构建 `BUILD SUCCEEDED`（并实测 iPad 离线导入 `dsh-linux-arm64-0.2.2-rc.5.tar.gz` 一次性成功，`deepseek-harness-acp 0.0.1` 启动 `models=3 configOptions=2`）。

### 4.4 虚拟机动态内存公式与会话真实终止（2026-12-02 续）
- **虚拟机初始化内存公式调整**：
  - 按 **`虚拟机内存 ≈（进程上限 − 约 500 MB 固定开销）× 0.6`**（向下按 64 MB 对齐，钳位至 `384...4096 MB`，无法采样时回退 `512 MB`）在启动时动态计算 VM RAM，彻底替代原先硬编码的 `384–512 MB` 上限（例如 8 GB iPad 约 5000 MB 进程上限 → 2688 MB VM + 1344 MB zram；12 GB 设备约 9000 MB 上限 → 4096 MB VM + 2048 MB zram）。
  - [qemu_bridge.h](../host/Sources/CQEMUBridge/include/qemu_bridge.h)、[qemu_bridge.c](../host/Sources/CQEMUBridge/src/qemu_bridge.c)：C 层钳位上限升至 `4096 MB`，并在 `mem_mb > 3072` 时自动改用 `-M virt` 开启 `highmem`（防止 `virt,highmem=off` 的 3 GiB 硬件限制导致 QEMU 退出）。
  - [QEMUVMManager.swift](../host/Sources/MobileCodeCore/Virtualization/QEMUVMManager.swift)、[AppModel.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Models/AppModel.swift)、[SettingsView.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/SettingsView.swift)、[HarnessCatalog.swift](../host/Sources/MobileCodeCore/Harness/HarnessCatalog.swift)：新增 `VMConfiguration.recommendedMemoryMB(processLimitMB:)`，设置页显示动态计算后的 `vm allocated` 与公式说明，`dsh` 在线安装脚本按 `/proc/meminfo` 60%（384–1536 MB）动态设置 Node 堆上限。
  - 同步更新 [README.md](../README.md)、[ARCHITECTURE.md](ARCHITECTURE.md)、[FRONTEND_API.md](FRONTEND_API.md) 中的内存口径。
- **会话与回合真实终止（解决“仅前台不再弹出信息、后台进程仍在跑”）**：
  - [ACPGuestBridge.swift](../host/Sources/MobileCodeCore/ACP/ACPGuestBridge.swift)：新增递归遍历 `/proc/<pid>/stat` 收集全部后代 PID（覆盖 `node-pty` / `setsid` 创建的独立进程组孙进程）；`signalProcGroup` 发送 `SIGTERM`/`SIGINT` 前先发 `SIGCONT` 解冻，按由深到浅顺序同时向 `-pgid` 与 `pid` 发信号，并在 800 ms 后自动升级为整棵进程树 `SIGKILL`；收到控制面 `signal`（`SIGTERM`/`SIGKILL`）时立即移出 `activeProcs` 并关闭子进程 `stdin`。
  - [ACPSessionManager.swift](../host/Sources/MobileCodeCore/ACP/ACPSessionManager.swift)：`stopSession(_:forceKill:)` 不再仅依赖 Slirp TCP FIN，而是始终先向客体桥接发送显式 `SIGTERM`/`SIGKILL` 信号再关闭连接。
  - [ApprovalGateway.swift](../host/Sources/MobileCodeCore/ControlPlane/ApprovalGateway.swift)：新增 `cancelPendingApprovals(forSession:reason:)` 并在 `clearSession` 中调用，关闭或强杀会话时立刻拒绝并唤醒所有阻塞等待中的审批 continuation。
  - [AgentControlPlane.swift](../host/Sources/MobileCodeCore/ControlPlane/AgentControlPlane.swift)、[AppModel.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Models/AppModel.swift)：`closeSession` 强制以 `forceKill: true` 终止 ACP/PTY 进程树并立即取消 Swift `pendingPrompts`、清理前台流式状态；`interrupt()` 支持两段式中止——首次点击发送 `session/cancel` 优雅取消，再次点击立即 `SIGKILL` 强杀客体整棵进程树并重置状态。
- **会话持久化（重开 App 保留会话与对话历史）**：
  - 新增 [SessionStore.swift](../host/Sources/MobileCodeCore/ControlPlane/SessionStore.swift)，将全部会话（标题、消息记录、Provider、模型、思考强度、Worktree/分支、权限模式与当前选中会话）原子写入 `Application Support/vm/sessions.json`。
  - [AgentControlPlane.swift](../host/Sources/MobileCodeCore/ControlPlane/AgentControlPlane.swift)、[MobileCodeEngine.swift](../host/Sources/MobileCodeCore/Facade/MobileCodeEngine.swift)、[AppModel.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Models/AppModel.swift)：冷启动（含无 VM 模式）自动恢复会话，处理 iOS 容器 UUID 变化时的路径重映射、将已退出客体进程状态重置为 `.idle`（懒启动不占内存）、还原每会话权限模式，并在恢复后的 ACP 会话首次追问时自动附带精简的历史续接上下文。
- **全新 App Logo（艺术化字母 M）**：
  - 在 [AppIcon.appiconset](../app/MobileCodeApp/Assets.xcassets/AppIcon.appiconset) 装配 1024×1024 多面折射玻璃与暖金（`#FAB283`）/蓝紫光晕艺术变形字母 **M** 图标（适配深色与 iOS Tinted 色调模式）。
- **熄屏 / 后台保活漏洞修复**：
  - [BackgroundKeepAliveManager.swift](../host/Sources/MobileCodeCore/HostRuntime/BackgroundKeepAliveManager.swift)、[MobileCodeEngine.swift](../host/Sources/MobileCodeCore/Facade/MobileCodeEngine.swift)：VM 启动后在前台即预热 `.playback + .mixWithOthers` 超低幅（`-120 dBFS`）静默音频，避免进入 `.background` 后激活会话被 iOS 拒绝；`willResignActive`/`.inactive` 提前接管保活；实现真实 `CLLocationManagerDelegate` 权限请求与状态回调（不再在未授权时误报定位保活已开启）；补齐 `routeChangeNotification` 与 `mediaServicesWereResetNotification` 断流自愈。
  - [MobileCodeApp.swift](../app/MobileCodeApp/MobileCodeApp.swift)、[AppModel.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Models/AppModel.swift)、[SettingsView.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/SettingsView.swift)：以 `UIApplication.beginBackgroundTask` 保护退后台异步切换窗口，在设置页新增「熄屏与后台保活」状态面板与一键申请定位双保险权限入口。
- **独立组件与依赖数据盘（`/dev/vdb` → `/data`，`vda` 保持不变）**：
  - [qemu_bridge.h](../host/Sources/CQEMUBridge/include/qemu_bridge.h)、[qemu_bridge.c](../host/Sources/CQEMUBridge/src/qemu_bridge.c)、[GuestDataDisk.swift](../host/Sources/MobileCodeCore/Virtualization/GuestDataDisk.swift)、[QEMUVMManager.swift](../host/Sources/MobileCodeCore/Virtualization/QEMUVMManager.swift)、[MobileCodeEngine.swift](../host/Sources/MobileCodeCore/Facade/MobileCodeEngine.swift)：新增第二块 virtio-blk 稀疏盘 `user-data.img`（APFS 稀疏按需占用，默认 16 GB，支持 8/16/32/64 GB 在线 `QMP block_resize` + `resize2fs` 无损扩容与 `fstrim` 空间回收）；首次启动自动格式化带 ext4 日志的 `/data`，并将 `/root/{.local,.claude,.codex,.config,.antigravity,.dsh,.cargo,go,.cache,.npm}` 平滑迁移并 bind-mount 至 `/data`，重置系统层不再丢失已装 CLI 与登录态。
  - [SettingsView.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/SettingsView.swift)：新增「组件与依赖盘 (/data)」管理面板（实时展示客体容量、iOS 实际稀疏占用、CLI/缓存拆解、在线扩容与一键清缓存 `fstrim`），重置沙盒拆分为「仅重置系统层（保留 CLI 与登录态）」与「全部重置」。
- **ACP 长回合 30 分钟超时修复**：
  - [ACPSessionClient.swift](../host/Sources/MobileCodeCore/ACP/ACPSessionClient.swift)：移除 `session/prompt` 的 1800 秒（30 分钟）固定墙钟超时限制（设为不限时，依赖连接/进程退出与用户中断兜底），避免长时自主任务在满 30 分钟时被误杀；同步放宽冷启动 `initialize` / `session/new`（120s）、`authenticate`（90s）、`bridge open`（35s）超时，并在收到响应时立即取消对应超时任务。
- **并发活跃会话上限升级**：
  - [HarnessScheduler.swift](../host/Sources/MobileCodeCore/ControlPlane/HarnessScheduler.swift)、[MobileCodeEngine.swift](../host/Sources/MobileCodeCore/Facade/MobileCodeEngine.swift)、[AppModel.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Models/AppModel.swift)、[SettingsView.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/SettingsView.swift)、[SessionSheets.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/SessionSheets.swift)：默认并发活跃 CLI 上限由 `1` 提升至 `4`；支持 `1–8` 有限上限，超过 `8` 自动切换为 **Unrestricted（不限制，不再自动 SIGSTOP 冻结旧会话）**，并按当前动态 VM 内存（`384–4096 MB`）重新标定内存预警阈值。
- **对话发送队列（撤回 / 修改 / 立即插入）**：
  - [AppModel.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Models/AppModel.swift)、[Composer.swift](../app/MobileCodeUI/Sources/MobileCodeUI/Views/Composer.swift)：前一条提示词仍在执行时，新输入默认进入每会话发送队列（不再并发冲突报错），当前回合结束后自动依次发送；输入框上方展示待发送队列，支持单条 **⚡ 立即插入**（优雅中断当前回合后立刻执行，超时自动强停兜底）、**✏️ 修改**（在输入框内原位编辑保存）与 **↩︎ 撤回**，输入框在执行中也提供直接 **⚡ 立即插入** 按钮。

---

## 5. 上轮改动文件（SwiftTerm + 模型强度）

| 文件 | 改动 |
|---|---|
| `app/MobileCodeUI/Package.swift`、两份 `Package.resolved` | 新增 SwiftTerm 1.11.2 |
| `app/MobileCodeUI/Sources/MobileCodeUI/Media/GuestTerminal.swift` | 新增：SwiftTerm 桥接与多宿主管理 |
| `app/MobileCodeUI/Sources/MobileCodeUI/Media/MediaContentViews.swift` | `TerminalMediaView` 改用 SwiftTerm |
| `app/MobileCodeUI/Sources/MobileCodeUI/Models/AppModel.swift` | 接线 `guestTerminal`；`createSession(effort:)`；`updateModelSettings`；建议模型、`modelFooter`、`modelSummary`、`effortLabel` |
| `app/MobileCodeUI/Sources/MobileCodeUI/Views/SessionSheets.swift` | `ModelEffortSection`、`SessionModelSheet`；新建会话与移交页改用之 |
| `app/MobileCodeUI/Sources/MobileCodeUI/Views/WorkspaceView.swift` | 路由 `.modelSettings(id)` |
| `app/MobileCodeUI/Sources/MobileCodeUI/Views/Composer.swift`、`SessionSidebar.swift` | 模型/移交菜单入口 |
| `host/Sources/MobileCodeCore/Virtualization/VirtioSerialBus.swift` | `activePTYSessionID`、`setTerminalSize`、spawn 尺寸改写、切换后补发 resize |
| `host/Sources/MobileCodeCore/Facade/MobileCodeEngine.swift` | `setTerminalSize`、`diagnostics` 与日志订阅 |
| `host/Sources/MobileCodeCore/Harness/DiagnosticLog.swift` | 新增 |
| `host/Sources/MobileCodeCore/Harness/HarnessManager.swift` | 登录成功后延迟结束进程（`postLoginGraceScale` 供测试缩放） |
| `host/Sources/MobileCodeCore/ControlPlane/ControlPlaneModels.swift` | `reasoningEffort`、`supportedEfforts`、`supportsModelFlag`、`modelArgs` |
| `host/Sources/MobileCodeCore/ControlPlane/AgentControlPlane.swift` | 启动时拼模型参数、`updateModelSettings`、提示词 `\r` 提交与 PTY 切换、忽略迟到退出 |
| `host/Sources/MobileCodeCore/ControlPlane/ProviderHandoffCoordinator.swift` | 去掉模型参数 |
| `host/Tests/MobileCodeCoreTests/HarnessManagerTests.swift` | 登录延迟结束的断言；新增 `ModelArgsTests` |

客体（`guest/`）与基础镜像本轮**未改动**，安装新版 App 不会重建 overlay，已装 CLI 与登录态保留。

---

## 5. 设备与部署

| 设备 | UDID | 系统 | 状态 |
|---|---|---|---|
| iPhone Air | `E9B2DAF3-156A-5ADD-B89B-0A2D3D0C7CCF`（无线） | iOS 27.3 | 已安装本轮构建；agy 已安装并登录 |
| iPad Air M3 | `FE0CA3BF-F37A-5B67-94CA-471CA42F9ADD` | iPadOS 27.3 | 已安装本轮构建；之前正在安装 dsh（安装新版 App 会重启 App，未装完需重装） |

构建与安装：

```bash
xcodebuild -project app/MobileCode.xcodeproj -scheme MobileCode -configuration Debug -destination 'generic/platform=iOS' -derivedDataPath <dd> -allowProvisioningUpdates build
```

```bash
xcrun devicectl device install app --device <UDID> <dd>/Build/Products/Debug-iphoneos/MobileCode.app
```

---

## 6. 已知限制

- QEMU 只能初始化一次，VM 停止后需重启 App。
- 未带调试器启动时 JIT 区域无法准备，需 StikDebug 的 UTM 脚本或 `run-device-jit.sh`。
- 基础镜像变化会重建 overlay，CLI 与登录态需重新安装/登录。
- 修改会话模型会重启 CLI，CLI 内的对话上下文丢失（可在终端里用 `/model` 避免）。
- 同一时间只有一个 PTY 连接 Channel 0；登录 PTY 固定 200 列，在窄终端里显示会错位（登录页的文本尾部不受影响）。
- 多行提示词按原样写入，`\n` 在部分 TUI 中不一定是换行；必要时直接在终端里输入。
- SwiftTerm 锁定 1.11.2（见 3.3）。
- 免费签名 7 天过期。

---

## 7. 待验证 / 下一步

真机待验证（本轮已装但尚未实测）：
1. 新建 agy 会话，确认全屏 TUI 渲染、键盘输入、输入框提交都正常。
2. agy 重新登录后不再崩溃（`crashes/` 无新文件，`harness.log` 中可见登录阶段与进程退出）。
3. 新建会话选模型/强度后，`harness.log` 或 `ps` 中能看到对应参数；已有会话改模型后 CLI 正常重启。
4. iPad 上 dsh 安装结果，以及 `dsh web` 预览。
5. 屏幕旋转、分屏时终端尺寸跟随、TUI 重新布局。

后续可做：
- 登录页改用 SwiftTerm（需解决登录 PTY 200 列与窄屏的矛盾，例如登录时用 OSC 8 / browsershim 获取完整链接后跟随终端尺寸）。
- 多行提示词使用 bracketed paste（根据 SwiftTerm 记录的 2004 模式决定）。
- 从 CLI 动态读取可用模型列表，替代固定建议。
- 安装 Metal Toolchain 后评估升级 SwiftTerm（Metal 渲染、更新的终端特性）。
