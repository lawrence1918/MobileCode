# MobileCode App（SwiftUI 前端）

```
app/
├── MobileCode.xcodeproj       # App target，链接 MobileCodeUI + ../host 的 MobileCodeCore
├── MobileCode-Info.plist      # 与 host/Config/Info.plist.fragment 一致，并入自动生成的 Info.plist
├── MobileCodeApp/             # @main 入口、AppDelegate（音频中断 / 通知审批）、Assets
└── MobileCodeUI/              # SwiftUI 包
    └── Sources/MobileCodeUI/
        ├── Theme/             # Skin / ThemeManager / 内置皮肤 / opencode 主题 JSON 编解码
        ├── Models/            # AppModel（桥接引擎各 AsyncStream）、FrontendBridge、DemoScript
        ├── Media/             # MediaCenter（布局决策）、卡片/全屏/右半屏面板、预览/Diff/图片/终端
        ├── Views/             # Root/Boot、Workspace 自适应外壳、会话栏、对话、输入框、设置、皮肤编辑器
        └── Components/        # opencode 风格基础组件
```

## 自适应布局

布局只由**当前窗口宽度**决定（`LayoutClass.resolve`，阈值 700pt），所以 iPad 分屏、台前调度、
iPhone Duo 折叠/展开都会自动切换，并通过 `MediaCenter.layoutChanged` 迁移正在展示的媒体：

| 宽度 | 设备 | 媒体出现时 | 点击 |
| --- | --- | --- | --- |
| < 700pt | iPhone / Duo 外屏 / 窄分屏 | 输入框上方弹出卡片（下滑收起） | 全屏展示（下拉关闭） |
| ≥ 700pt | iPad / Duo 展开 | 自动停靠到窗口右半边（多标签） | 在右半边切换 |

## 皮肤

- 内置：OpenCode（默认）、Tokyo Night、Catppuccin、Gruvbox、Nord，各含深/浅两套。
- 自定义：长按任意皮肤 → 复制并编辑；可改 19 个配色槽、字体、字号/行距、圆角/边框/色条/密度、壁纸。
- 导入/导出：MobileCode 皮肤 JSON，或 **opencode 主题 JSON**（`defs` 引用与 `{dark, light}` 变体均支持）。
- 存储：`Application Support/Skins/<id>.json`。

## 真机构建

```bash
xcodebuild -project app/MobileCode.xcodeproj -scheme MobileCode -destination 'id=<设备 UDID>' -allowProvisioningUpdates build
```

当前使用 Personal Team（免费）签名。App ID `com.gcr8f42zh4.mobilecode` 已通过
[GetMoreRam](https://github.com/hugeBlack/GetMoreRam) 在服务器端开启 Increased Memory Limit
（Xcode 界面不提供该选项，但开发者服务 API 接受），因此 target 使用 `app/MobileCode.entitlements`，
其中只有 `com.apple.developer.kernel.increased-memory-limit`，Xcode 自动签名可正常下发带该键的描述文件。
`host/Config/MobileCode.entitlements` 里的 `extended-virtual-addressing` 未在此 App ID 上开启，所以没有使用它。
换用其他 Bundle ID 时需要先对新 ID 重复 GetMoreRam 步骤。免费描述文件 7 天过期，需要重新构建安装。

实测（2026-12-02，`os_proc_available_memory` + `phys_footprint`；设置 → 运行状态 中可见）：

| 设备 | 无权限 | 有权限 |
| --- | --- | --- |
| iPhone Air（12 GB） | ≈3375 MB | ≈6143 MB |
| iPad Air M3（8 GB） | ≈5119 MB | ≈8191 MB |

未打包 `base-debian-arm64.qcow2` 与 `Image` 时，App 以演示模式运行。

## 真实 Debian 引擎

```bash
scripts/build-kernel.sh                         # dist/Image（Linux 6.12，virtio/9p/zram 内建，无 initramfs）
docker buildx build --platform linux/arm64 --load -f guest/image/Dockerfile -t mobilecode-debian-arm64:latest .
guest/image/pack-image.sh                       # dist/base-debian-arm64.qcow2（zstd，4 GiB 虚拟容量）
scripts/vendor-qemu-ios.sh <UTM Sysroot-ios-arm64>   # app/Vendor/QEMU/Frameworks（25 个框架，≈53 MB）
```

- QEMU 使用 UTM 预编译的 iOS 版（QEMU 10.0.12 utm-edition，含 iOS 26+ TXM 的 `brk #0x69` JIT 握手），
  `CQEMUBridge` 在运行时 `dlopen` 它，在独立线程里跑 `qemu_init / qemu_main_loop`；QEMU 调用 `exit()` 只结束该线程。
  QEMU 全局状态只能初始化一次，VM 停止后需重启 App 才能再次启动。
- Xcode 的 “Embed Engine” 构建阶段（`scripts/embed-engine.sh`）嵌入并签名框架、打包内核与镜像。
- 日志：`Application Support/vm/console.log`（客体串口）与 `qemu.log`（QEMU stderr），启动页实时显示。
- overlay 的 backing file 记录为相对名，指向每次启动刷新的符号链接，因为 iOS 每次安装都会改变容器绝对路径。

### JIT（iOS 26+ / TXM）

QEMU 必须带 `split-wx=on`：先映射 RX，再用 `mach_vm_remap` 建 RW 别名，然后在调试器附加时执行 `brk #0x69`
（x0=地址，x1=大小），由调试器向每个 16 KB 页写一个字节，之后这些页才能执行。

- 真机脱离 Mac：在 StikDebug 中为本 App 选择 UTM（brk #0x69）脚本。StikDebug 的默认方式是附加后立即分离：
  这样 QEMU 分配代码缓冲时没有调试器，不会发出 brk，区域得不到准备，vCPU 会永远停在第一条指令上。
  App 现在会在启动前检查 P_TRACED，此时直接报错并提示改用 UTM 脚本；若客体 45 秒内没有任何串口输出，也会报告停滞，
  不再等满启动超时。
- 开发时用 Mac 代替 StikDebug（USB/Wi-Fi 配对的设备）：

```bash
scripts/run-device-jit.sh <设备 UDID>
```

它以暂停状态启动 App，用 Xcode 的 lldb 附加，接住 `brk #0x69`，准备 64 MB 区域（约 65 秒，逐页写），
通过 gdb-remote `P` 包把 PC 跳过 brk，恢复执行后再分离。`mc_bt` / `mc_detach` 见 `scripts/lldb_jit.py`。

实测（iPad Air M3，iPadOS 27.3）：JIT 区域准备完成后，客体内核到 PID 1 `boot ready` 用时 269 ms（客体计时），
zram 240 MB、9p 工作区、两条 virtio 通道均正常，App 进入真实工作区。

## Agent Harness 安装与登录

基础镜像不再预装任何 agent CLI（镜像从 604 MB 降到约 162 MB）。在 **设置 → Agent Harness** 中按需安装和登录：

| harness | 安装方式 | 登录方式 |
|---|---|---|
| claude | `npm i -g @anthropic-ai/claude-code` | `claude auth login`（订阅 / Console）：打开登录页，把页面上的授权码粘贴回来；或 `ANTHROPIC_API_KEY` |
| codex | `npm i -g @openai/codex` | `codex login`（回调到虚拟机 127.0.0.1:1455）或 `--device-auth` 设备码；或 API Key（`codex login --with-api-key`） |
| agy（Antigravity） | `antigravity.google/cli/install.sh` → `~/.local/bin/agy` | 首次启动 `agy` 时用 Google 账号登录 |
| dsh（DeepSeek Harness） | build-essential + `npm i -g @deepseek-ai/dsh` | `DEEPSEEK_API_KEY`；会话启动 `dsh web`，在媒体面板中打开 `http://localhost:3080` |
| opencode | `npm i -g opencode-ai` | `opencode auth login`（交互式） |

实现要点：

- 安装和登录命令跑在虚拟机 PTY 里，输出实时显示在对应页面；安装结束由 `process.exited` 通知，状态检查走 `exec.run`（`host/Sources/MobileCodeCore/Harness/`）。
- PID 1 装了 `$BROWSER` / `xdg-open` 代理（`guest/pid1/internal/browsershim`），CLI 想“打开浏览器”时，链接通过 `guest.open_url` 交给 App，再用系统认证浏览器（`ASWebAuthenticationSession`）打开。登录全程由用户本人完成。
- OAuth 回调服务器（如 codex 的 127.0.0.1:1455）和 `dsh web` 只监听回环地址，Slirp `hostfwd` 无法直达。PID 1 的 `loopfwd` 会把仅监听回环地址的端口中继到 eth0（10.0.2.15），所以 iOS 侧 `127.0.0.1:<port>` → hostfwd → 中继 → CLI 这条链路能通。本地 Vite 等 dev server 也因此能被预览。
- API Key 存在 iOS 钥匙串，启动对应 CLI 时作为环境变量注入；codex 的 key 通过它自己的登录命令写入 `~/.codex/auth.json`。
- CLI 和登录态都在 `user-overlay.qcow2` 里。重置沙盒或基础镜像变化（overlay 重建）后需要重新安装、重新登录。

### 终端、模型与诊断日志

- 终端面板使用 SwiftTerm（v1.11.2，无 Metal/插件依赖）完整模拟 xterm，claude / codex / agy 等全屏 TUI 可直接操作；点终端区域或「键盘」按钮弹出键盘，PTY 尺寸跟随面板大小（登录 PTY 固定 200 列，避免授权 URL 被折行）。
- 新建会话可选模型与思考强度（claude `--model/--effort`、codex `-m` + `model_reasoning_effort`、agy `--model/--effort`、opencode `--model`），留空即 CLI 默认；已有会话可在输入框下方的 agent 菜单或侧栏长按菜单里修改（会重启该 CLI 进程）。
- 设备诊断日志：`Library/Application Support/vm/harness.log`（PTY 输出去 ANSI + harness 事件，2 MB 轮转），可用
  `xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer --domain-identifier com.gcr8f42zh4.mobilecode --source "Library/Application Support/vm/harness.log" --destination harness.log` 拉取。

完整进展与问题记录见 [docs/PROGRESS.md](../docs/PROGRESS.md)。

## 无触控 UI 验证（仅演示模式）

```bash
xcrun devicectl device process launch --terminate-existing --device <UDID> com.gcr8f42zh4.mobilecode -- -MCAutoplay prompt,fullscreen -mc.skin.selected nord -mc.skin.appearance light
```

`prompt` 跑一轮生成 diff/预览/截图媒体，`fullscreen` 打开弹出的卡片，`session2` 切换会话；
`-mc.skin.*` 只在本次启动生效，不会持久化。
