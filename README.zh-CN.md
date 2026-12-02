<div align="center">

[English](README.md) | **简体中文**

</div>

# MobileCode

<p align="center">
  <a href="https://github.com/lawrence1918/MobileCode/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/lawrence1918/MobileCode?label=release"></a>
  <a href="https://github.com/lawrence1918/MobileCode/actions/workflows/release.yml"><img alt="Build" src="https://github.com/lawrence1918/MobileCode/actions/workflows/release.yml/badge.svg"></a>
</p>

> **面向 iOS / iPadOS 的本地 Debian ARM64 虚拟机 + 原生 SwiftUI 多 Agent 编码工作台**
>
> 在 iPhone / iPad 上直接运行官方 **Claude Code、Codex、Antigravity CLI (`agy`)、OpenCode、DSH (`dsh`)** 与完整 Linux ARM64 工具链（Node.js / Git / Python / uv / ripgrep），配合原生控制面、实时权限审批、Git Worktree 隔离、发送队列与息屏后台保活，实现真正可脱离云端主机的移动端 Vibe Coding。

## 演示视频

https://github.com/user-attachments/assets/6c7c6492-de10-4e00-9c94-8b2702e55779

> 如果播放器未加载，可[下载演示视频](docs/media/MobileCode.mp4)。

---

## 核心特性

- **原生 glibc Linux 沙盒**：内置精简 Debian Bookworm Slim (ARM64) + 自研 Go PID 1（无 `systemd`，基础内存 ~45 MB），通过开启多线程 TCG JIT 的 QEMU 以接近原生的速度运行官方 Node.js / Rust Agent CLI。
- **三层存储架构（系统 / 数据 / 代码分离）**：
  - `/dev/vda`：只读基础镜像 + CoW 系统覆盖层（4 GiB），支持无损重置系统层。
  - `/dev/vdb` → `/data`：独立 APFS 稀疏 ext4 数据盘（默认 16 GB，写多少占多少），支持**在线扩容（8 / 16 / 32 / 64 GB）**与 **`fstrim` 空间回收**，持久化保存 5 套 Agent CLI、登录凭据与 `pip/uv/npm` 缓存。
  - `/workspace`：Virtio-9P 零拷贝挂载 iOS `Documents/Workspaces`，在系统「文件」App 直接读写代码，与内置原生 Diff / 图片查看器共享同一份物理文件。
- **动态 VM 内存与 zram**：启动时按当前 iOS 进程 Jetsam 限额自动计算虚拟机内存，并自动挂载 50% 容量的 `zram` 压缩交换区吸收编译与包安装尖峰。
- **多 Agent 统一控制面（ACP + t3code 模式）**：
  - 支持 **Claude Code / Codex / Antigravity (`agy`) / OpenCode / DSH**（ACP JSON-RPC）、**Native Swift API**（直连 OpenAI / Anthropic / OpenRouter / DeepSeek，零容器开销）以及 **Interactive Shell**。
  - **四档实时权限控制**：`审批确认` / `自动编辑` / `自动运行` / `完全放行`，聊天输入框底部随时切换，无需重启 Agent。
  - **跨引擎无间断移交（Handoff）**：同一会话、同一 Git Worktree 内生成 `.mobilecode-handoff.md`，一键将任务移交给其他 Provider 继续执行。
  - **发送队列**：Agent 执行中继续输入自动排队，支持**撤回、行内修改、⚡ 立即中断当前回合插入执行**。
  - **并发调度与持久化**：默认同时活跃 **4** 个会话（可调 `1–8`，超过 `8` 自动切换为 **Unrestricted 不限制**）；会话历史跨 App 重启自动持久化恢复；支持无限时长单回合执行（无硬超时截断）与真实 `/proc` 进程树清理。
- **息屏抗打断双保险保活**：前台预热超低幅（`-90 dBFS`）循环静默音频 + iOS 17+ `CLBackgroundActivitySession` & 3 km 基站低功耗定位兜底，实测在 iPhone / iPad 息屏后台持续运行 30 分钟以上不中断。
- **多端自适应 UI、皮肤与双语**：iPad 分栏 / iPhone 浮窗全屏媒体卡片，内置终端、Unified Diff、本地 Web 预览（`WKWebView`）、opencode 兼容皮肤系统，并支持 **简体中文 / English / 跟随系统** 实时切换。

---

## 一、App 架构

### 1.1 四层总体架构

```text
+---------------------------------------------------------------------------------------+
| Layer 4: SwiftUI 控制面与多 Agent 编排层 (MobileCodeUI + MobileCodeCore/ControlPlane)   |
|  [多会话 & 持久化] [发送队列] [四档实时权限] [Git Worktree & Diff] [Handoff] [Native API] |
+-------------------------------------------^-------------------------------------------+
                                            | ACP JSON-RPC (:47200) / Virtio-Serial / 9P
+-------------------------------------------v-------------------------------------------+
| Layer 3: iOS 宿主系统桥接与生存保障层 (MobileCodeCore/HostRuntime & Harness)            |
|  [iOS 26+ TXM/StikDebug JIT] [音频+定位双保活] [Jetsam 瘦身] [OAuth 桥接] [Keychain]    |
+-------------------------------------------^-------------------------------------------+
                                            | C FFI (CQEMUBridge -> libqemu-aarch64)
+-------------------------------------------v-------------------------------------------+
| Layer 2: QEMU TCG 虚拟化与通信总线 (MobileCodeCore/Virtualization)                      |
|  [ARM64->ARM64 多线程 TCG JIT] [Virtio-9P] [Virtio-Serial x2] [Virtio-Blk x2] [Slirp]  |
+-------------------------------------------^-------------------------------------------+
                                            | 硬件虚拟化边界
+-------------------------------------------v-------------------------------------------+
| Layer 1: 预烘焙 Debian ARM64 虚拟机沙盒 (Guest OS)                                      |
|  [Debian Bookworm Slim (glibc)] [Go PID 1: mobilecode-init] [50% zram]                |
|  [vda: Base QCOW2 + Overlay] [vdb: /data 稀疏数据盘] [/workspace: 9P 共享工作区]        |
|  [ACP Bridge] [Claude Code / Codex / agy / OpenCode / dsh / Node / Git / Python / uv] |
+---------------------------------------------------------------------------------------+
```

### 1.2 各层详细设计

#### Layer 1：Debian ARM64 虚拟机、PID 1 与三层存储
- **为什么选择 Debian Bookworm Slim (glibc)**：相比 Alpine (musl)，原生 glibc 环境可直接运行所有官方预编译 ARM64 二进制（Node.js、Rust、Python wheel、官方 Agent CLI），避免动态链接库兼容问题。
- **极简 Go PID 1（`guest/pid1/mobilecode-init`）**：剔除 `systemd`，开机 2 秒内完成 `/proc`/`/sys`/`/dev`、`/workspace`（9P）、`/data`（ext4 journaled）挂载、`/root` 符号链接自动迁移、`zram` 初始化与网络配置，基础常驻内存控制在 ~45 MB。
- **三层存储分离**：
  | 设备 / 挂载点 | 宿主文件 | 默认容量 | 用途与特性 |
  | --- | --- | --- | --- |
  | `/dev/vda` → `/` | `base-debian-arm64.qcow2` + `user-overlay.qcow2` | 4 GiB（基础镜像压缩约 162 MB） | Debian 系统层与只读底包；支持仅重置系统层而不丢 CLI 与代码 |
  | `/dev/vdb` → `/data` | `Application Support/vm/user-data.img` | 16 GB 稀疏 raw ext4（可在线扩至 32 / 64 GB） | 存放 5 套 Agent CLI、登录凭据（`.claude`/`.codex`/`.config` 等）与包缓存；APFS 按需占用，支持一键清理缓存 + `fstrim` 回收物理空间 |
  | Virtio-9P → `/workspace` | `Documents/Workspaces/` | 共享设备存储 | 代码仓库与 Git Worktree，零拷贝直连宿主「文件」App |
- **动态内存公式**：启动时读取当前 iOS 进程 Jetsam 限额 `processLimitMB`，按以下公式自动分配 VM RAM：
  $$\text{VM RAM} = \mathrm{clamp}_{[384,\,4096]}\!\left(\left\lfloor\frac{(\text{processLimitMB} - 500) \times 0.6}{64}\right\rfloor \times 64\right)\text{ MB}$$
  当 VM 内存大于 `3072 MB` 时自动启用 QEMU `-M virt,highmem=on`；同时在 Guest 内创建 50% 容量的 `zram` 压缩交换分区。

#### Layer 2：QEMU TCG 虚拟化与通信总线
- **嵌入引擎**：通过 `app/Vendor/QEMU/Frameworks` 链接 UTM 预编译的 `qemu-aarch64-softmmu.framework` 及其 `@rpath` 依赖，并由 `host/Sources/CQEMUBridge` 提供 C 桥接（含 `mc_qemu_block_resize` 在线扩容接口）。
- **同构多线程 JIT**：`-accel tcg,thread=multi -cpu max`，配合宿主 JIT 权限将 ARM64 客户机指令实时翻译为原生 ARM64 机器码。
- **通信总线**：
  - **Virtio-9P**：挂载 `Documents/Workspaces` 到 `/workspace`。
  - **Virtio-Serial Channel 0（`/dev/vport0p1`）**：交互式伪终端（PTY）原始字节流，驱动内置终端视图。
  - **Virtio-Serial Channel 1（`/dev/vport0p2`）**：结构化 JSON-RPC 2.0 控制总线，承载命令执行、进程树终止、审批钩子、内存遥测与心跳。
  - **Slirp 用户态网络 + 动态端口转发**：自动转发 Guest ACP Bridge（默认 `47200`）、开发服务器端口（如 `localhost:3000` / `5173` 到内置 `WKWebView` 预览）以及 OAuth 本地回调端口。

#### Layer 3：iOS 宿主权限、TXM JIT 与息屏双保险保活
- **Entitlements**：
  - `get-task-allow = true`（Debug 签名自动注入，启用 JIT 内存页映射）。
  - `com.apple.developer.kernel.increased-memory-limit = true`（提升前后台 Jetsam 内存上限）。
- **iOS 26+ TXM JIT 状态机**：冷启动探测 `CS_DEBUGGED` 标志；未激活时引导跳转至 `stikdebug://`（配合 LocalDevVPN 与 `brk #0x69` 脚本），完成 `JIT26PrepareRegion` 预授权后自动返回并拉起 QEMU。
- **息屏与后台双保险保活**：
  1. **主通道（静默音频）**：VM 启动后即在前台预热 `AVAudioPlayer` 播放 44.1 kHz 超低幅（`-90 dBFS`）循环 WAV（`.playback` + `.mixWithOthers`），锁屏或切后台瞬间无缝保持活跃；监听音频打断（来电/媒体播放）、路由变更和媒体服务重置后自动恢复。
  2. **兜底通道（低功耗定位）**：配合 iOS 17+ `CLBackgroundActivitySession` 与 `CLLocationManager`（`kCLLocationAccuracyThreeKilometers` 仅基站级定位，功耗极低），即使音频会话被系统抢占仍能阻止 `runningboardd` 挂起进程。
  3. **退后台内存瘦身**：`sceneDidEnterBackground` 瞬间通过 `beginBackgroundTask` 保护过渡并释放非必要 `WKWebView` 资源，将宿主 RSS 压至最低。
- **OAuth 无缝桥接**：监听 Guest CLI 输出的 `https://...` 授权链接与本地回环端口，自动拉起 `ASWebAuthenticationSession` 完成登录并将回调转发回容器内。

#### Layer 4：Swift 控制面与多 Agent 编排
- **ACP 统一桥接**：容器内运行 `/run/mobilecode-acp-bridge.mjs`，将不同 Agent CLI 的工具调用、思考流、计划列表、模型/思考强度切换与权限请求标准化为 ACP JSON-RPC 事件流，由 Swift `ACPSessionClient` 消费（单回合 `session/prompt` 无硬超时限制）。
- **四档实时权限（t3code 模式）**：
  - `approval-required`（审批确认）：文件写入与 Shell 命令均弹出审批卡片。
  - `auto-accept-edits`（自动编辑）：自动放行文件编辑，仅审批 Shell 命令。
  - `auto`（自动运行）：自动放行编辑与常规命令，高危操作（如递归删除、敏感路径）仍弹窗确认。
  - `full-access`（完全放行）：跳过审批，全自动执行。
- **调度与进程管理**：
  - 并发上限默认为 `4`，可调节 `1–8`（超出时 LRU `SIGSTOP` 冻结旧 CLI），设到 `8` 以上自动切换 `Unrestricted` 不限制模式，并结合当前动态 VM RAM 给出实时内存预算条。
  - 两段式中断：首次点击发送优雅 `session/cancel`；再次点击强制清理 `/proc` 下整个子进程树（`SIGCONT` + 递归 `SIGKILL`）并解除挂起的审批。
  - 会话元数据与聊天记录持久化在 `Application Support/vm/sessions.json`，重启后自动恢复并在首次继续对话时注入上下文。

### 1.3 目录结构

```text
mobilecode/
├── .github/workflows/
│   └── release.yml             # CI：编译虚拟机、dsh 离线包与 IPA，并发布 Release
├── app/
│   ├── MobileCode.xcodeproj        # iOS / iPadOS 主工程（含 Embed Engine 构建阶段）
│   ├── MobileCodeApp/              # App 入口与 Assets（含 AppIcon）
│   ├── MobileCodeUI/               # 本地 SwiftUI 包（多端布局、会话、媒体、皮肤、双语）
│   ├── MobileCode-Info.plist       # 后台模式、文件共享、URL Schemes、本地化声明
│   ├── MobileCode.entitlements     # increased-memory-limit 等权限配置
│   └── Vendor/QEMU/Frameworks/     # 经脚本拷贝的 UTM QEMU Frameworks（不入库）
├── host/
│   ├── Package.swift               # MobileCodeCore + CQEMUBridge Swift Package
│   ├── Sources/CQEMUBridge/        # C/ObjC 桥接（QEMU 启动、TXM JIT、块设备在线扩容）
│   ├── Sources/MobileCodeCore/     # Virtualization / HostRuntime / ControlPlane / ACP / Harness / Facade
│   └── Tests/MobileCodeCoreTests/  # 宿主机核心单元测试（swift test）
├── guest/
│   ├── pid1/                       # Go 编写的轻量 PID 1（mobilecode-init）与审批钩子
│   └── image/                      # Debian ARM64 基础镜像烘焙脚本与 Dockerfile
├── scripts/
│   ├── vendor-qemu-ios.sh          # 从 UTM sysroot 导入 QEMU Frameworks
│   ├── build-guest.sh              # 交叉编译 linux/arm64 PID 1 与钩子二进制
│   ├── build-kernel.sh             # 编译精简 ARM64 Linux 6.12 内核
│   ├── embed-engine.sh             # Xcode 构建时自动打包内核、镜像与 Frameworks
│   ├── run-device-jit.sh           # Mac 连接真机一键以 JIT 调试态启动 App
│   ├── lldb_jit.py                 # iOS 26+ TXM brk #0x69 LLDB JIT 辅助脚本
│   └── build-dsh-bundle.sh         # 可选：离线打包 dsh linux/arm64 .tar.gz 安装包
└── docs/                           # 详细架构、协议、前端 API、构建与真机验证记录
```

---

## 二、安装方法

> **推荐直接使用 [Releases](https://github.com/lawrence1918/MobileCode/releases/latest) 中的预编译文件。** 每个版本都由 [GitHub Actions](.github/workflows/release.yml) 从源码编译，包含已内置虚拟机引擎、可直接侧载的 IPA。只有需要修改 App 时才需要按 2.2 自行编译。

### 2.1 安装预编译版本（推荐）

| Release 文件 | 用途 |
| --- | --- |
| `MobileCode-<版本>.ipa` | App 本体，已内置 QEMU 引擎、Linux 内核 `Image` 与 `base-debian-arm64.qcow2`；ad-hoc 签名，含 `get-task-allow` 与 `increased-memory-limit` |
| `dsh-linux-arm64-<版本>.tar.gz` | 可选的 `dsh` 离线安装包（自带 Node.js） |
| `Image`、`kernel.config`、`base-debian-arm64.qcow2` | 客体内核与 Debian 基础镜像（IPA 已内置，供参考或自行构建） |
| `SHA256SUMS.txt` | 校验和 |

1. **下载**：从 [最新 Release](https://github.com/lawrence1918/MobileCode/releases/latest) 下载 `MobileCode-<版本>.ipa`。
2. **侧载安装**：使用 **SideStore** / **AltStore** 以你自己的 Apple ID 安装，或导入 **LiveContainer**。免费 Apple ID 签名 7 天有效，SideStore / AltStore 会自动续签。
3. **配置 JIT**（虚拟机全速运行所需）：在设备上安装 **StikDebug** 与 **LocalDevVPN**，并在 StikDebug 中为 MobileCode 启用 UTM（`brk #0x69`）脚本，详见 [3.1](#31-启动-app-并激活-jit)。不开 JIT 也可使用 **仅用 Native API** 模式。
4. **可选：离线安装 `dsh`**：下载 `dsh-linux-arm64-<版本>.tar.gz` 存入「文件」App，在 MobileCode **设置 → Agent Harness → 导入压缩包** 中导入。

> `increased-memory-limit` 仅在你签名所用的 App ID 已开启该能力时生效（付费开发者账号，或免费账号借助 [GetMoreRam](https://github.com/hugeBlack/GetMoreRam)），否则虚拟机内存会自动下调。

### 2.2 从源码编译（可选）

[Build & Release 工作流](.github/workflows/release.yml) 在 CI 中执行的就是以下步骤（内核与镜像用 `ubuntu-24.04-arm`，IPA 用 `xcode-27`）；推送 `v*` 标签即会自动发布新版本。

#### 2.2.1 环境前置要求

| 项目 | 要求 |
| --- | --- |
| **构建主机** | macOS（推荐 Apple Silicon）+ Xcode 16+ + Command Line Tools |
| **目标设备** | iPhone / iPad（arm64，推荐内存 ≥ 6 GB；支持 iOS 17–27+，iOS 26+ 需配合 TXM JIT 工具） |
| **QEMU 引擎** | UTM 官方构建产物 `sysroot-ios-arm64`（含 `qemu-aarch64-softmmu.framework`） |
| **自签 / 脱离电脑 JIT（推荐）** | 设备端安装 **StikDebug**（启用 UTM `brk #0x69` 脚本）+ **LocalDevVPN** |
| **重编 Guest 镜像/内核（可选）** | Docker / OrbStack（`linux/arm64`）+ Go 1.22+ |

#### 2.2.2 第一步：克隆仓库并导入 QEMU 引擎

从 [UTM Releases / Actions](https://github.com/utmapp/UTM) 获取 `sysroot-ios-arm64` 目录后，运行脚本将其中的 QEMU Frameworks 拷贝到 `app/Vendor/QEMU/Frameworks`：

> 捷径：CI 使用的同一份框架已作为 `qemu-ios-frameworks.zip` 发布在构建依赖 Release [`deps-qemu-ios`](https://github.com/lawrence1918/MobileCode/releases/tag/deps-qemu-ios) 中，直接解压到 `app/Vendor/QEMU/` 即可，无需运行脚本。

```bash
git clone https://github.com/lawrence1918/MobileCode.git
cd MobileCode

# 导入预编译 QEMU 10 iOS Frameworks（含 iOS 26+ TXM JIT 支持）
./scripts/vendor-qemu-ios.sh /path/to/sysroot-ios-arm64
```

#### 2.2.3 第二步：准备 Linux 内核与 Debian 基础镜像

`Xcode` 构建阶段的 `scripts/embed-engine.sh` 会自动从 `dist/` 打包内核 `Image` 与基础镜像 `base-debian-arm64.qcow2`。若 `dist/` 尚未包含这两个文件，可按需构建：

```bash
# 1. 交叉编译 Guest PID 1 与审批钩子（输出到 dist/guest-bin/）
./scripts/build-guest.sh

# 2. 编译精简 ARM64 Linux 6.12 内核（输出到 dist/Image）
./scripts/build-kernel.sh

# 3. 烘焙 Debian Bookworm Slim ARM64 QCOW2 基础镜像（输出到 dist/base-debian-arm64.qcow2，约 162 MB）
./guest/image/bake-image.sh
```

> 如果已有预构建的 `dist/Image` 与 `dist/base-debian-arm64.qcow2`，可直接跳过此步。

#### 2.2.4 第三步：配置 Xcode 签名与 Entitlements

1. 使用 Xcode 打开 `app/MobileCode.xcodeproj`。
2. 选中 `MobileCode` Target → **Signing & Capabilities**：
   - 选择你的 Apple Developer Team（个人免费账号或付费开发者账号均可）。
   - 修改 **Bundle Identifier** 为你自己的唯一标识（例如 `com.<your-id>.mobilecode`）。
3. **关于 `increased-memory-limit` 权限**：
   - `app/MobileCode.entitlements` 默认包含 `com.apple.developer.kernel.increased-memory-limit = true`，用于提高 iOS Jetsam 内存上限（让虚拟机获得更多 RAM）。
   - 付费开发者账号可在 Apple Developer Portal 为 App ID 勾选 *Increased Memory Limit*；个人免费账号可借助 GetMoreRam 启用，或若仅做基础测试也可在 `app/MobileCode.entitlements` 中暂时移除该键（VM 内存会自动按实际限额下调）。
   - **请使用 `Debug` 配置构建**，Xcode 会自动注入 `get-task-allow = true`（JIT 必需）。

#### 2.2.5 第四步：编译并安装到 iPhone / iPad

##### 方式 A：通过 Xcode 直接安装
连接 iPhone / iPad → 顶部目标选择真机 → 按 **`⌘B`** 构建（首次连接可直接 **`⌘R`** 安装并运行）。

##### 方式 B：命令行 `xcodebuild` + `devicectl` 安装
```bash
# 查看已连接设备的 Identifier (UDID)
xcrun devicectl list devices

# 构建真机 Debug 包
xcodebuild \
  -project app/MobileCode.xcodeproj \
  -scheme MobileCode \
  -configuration Debug \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/dd \
  -allowProvisioningUpdates \
  build

# 安装到真机
xcrun devicectl device install app \
  --device <DEVICE_UDID> \
  build/dd/Build/Products/Debug-iphoneos/MobileCode.app
```

##### 方式 C：自签侧载安装（SideStore / AltStore / LiveContainer）
可将上述生成的 `MobileCode.app` 打包为 `Payload/MobileCode.app` → 压缩为 `MobileCode.ipa`，通过 SideStore / AltStore 或 LiveContainer 导入签名安装（需保持 `get-task-allow` 开启以配合 StikDebug 激活 JIT）。

#### 2.2.6 第五步（可选）：构建离线 `dsh` 安装包

每个 [Release](https://github.com/lawrence1918/MobileCode/releases/latest) 都附带预编译的离线包。如需自行构建（macOS 或 Linux，无需 Docker）：

```bash
./scripts/build-dsh-bundle.sh
# 产物位于 dist/dsh-bundle/dsh-linux-arm64-<version>.tar.gz
```

---

## 三、启动指引

### 3.1 启动 App 并激活 JIT

iOS 上运行高速 QEMU TCG 需要为进程开启 JIT 权限（`CS_DEBUGGED` + iOS 26+ TXM RX 内存页授权），支持以下三种启动方式：

#### 方式 1：脱离电脑在设备上直接启动（推荐：LocalDevVPN + StikDebug）
1. 在 iPhone / iPad 上安装 **LocalDevVPN** 与 **StikDebug**（并确保在 StikDebug 中已导入/启用支持 `brk #0x69` 握手的 **UTM 脚本**）。
2. 打开 **LocalDevVPN** 并连接本地回环 VPN。
3. 打开 **MobileCode**，App 启动时自动检测 `CS_DEBUGGED`：
   - 若尚未激活 JIT，启动页会提示并给出跳转按钮 → 点击跳转到 **StikDebug**，附加到 MobileCode 进程。
   - 激活完成后切回 **MobileCode**，App 将自动完成 TXM RX 区域预分配并在 **2–5 秒内**启动 Debian ARM64 虚拟机进入工作台。

#### 方式 2：连接 Mac 命令行一键带 JIT 启动（开发调试推荐）
无需打开 StikDebug，直接通过 Mac 上的 `devicectl` + `lldb` 完成 iOS 26+ `brk #0x69` JIT 握手：

```bash
./scripts/run-device-jit.sh <DEVICE_UDID> brk <YOUR_BUNDLE_ID>
# 示例：
# ./scripts/run-device-jit.sh FE0CA3BF-F37A-5B67-94CA-471CA42F9ADD brk com.gcr8f42zh4.mobilecode
```

#### 方式 3：不启动虚拟机，直接体验（Native API 模式）
如果当前设备不便开启 JIT，可在启动界面点击右上角/底部的 **「仅用 Native API」**（`Native API Only`）跳过虚拟机，在「设置 → Native API」填入任意 OpenAI 兼容或 Anthropic API Key 即可直接开始编程对话。

---

### 3.2 首次进入工作台配置清单

1. **切换界面语言与皮肤**：
   - 点击侧边栏左下角齿轮进入 **设置（Settings）→ 外观与语言（Appearance & Language）**。
   - **语言（Language）**支持 `跟随系统 / 简体中文 / English` 实时切换，无需重启。
   - 可在 **皮肤（Skin）**中选择内置主题，或导入/导出 opencode 主题 JSON 与自定义壁纸。

2. **安装与登录 Agent CLI**：
   - 进入 **设置 → Agent Harness**。
   - 按需点击安装 **Claude Code (`claude`)**、**Codex (`codex`)**、**Antigravity (`agy`)**、**OpenCode (`opencode`)** 或 **DSH (`dsh`)**（也支持点击「导入压缩包」离线安装 `.tar.gz`）。
   - 所有 CLI 均安装到独立数据盘 `/data`，升级基础镜像或重置系统层后仍完整保留。
   - 安装完成后选择登录方式：
     - **浏览器 OAuth 登录**：自动拉起系统 `ASWebAuthenticationSession`，登录成功后回调自动透传给虚拟机。
     - **授权码粘贴 / API Key**：API Key 安全存储在 iOS 钥匙串（Keychain），仅在拉起对应 CLI 时注入。

3. **开启息屏后台保活兜底（强烈推荐）**：
   - 进入 **设置 → 息屏与后台保活**。
   - 静默音频主通道在 VM 启动后自动生效；点击授予 **「始终允许」低功耗定位权限**，确保在锁屏期间接听电话、刷视频或切其他音频 App 时虚拟机依然持续运行不挂起。

4. **调整数据盘与并发上限（可选）**：
   - **数据盘管理（`/data`）**：默认 16 GB 稀疏盘（实际按写入量占用空间），可在设置中一键在线扩容至 **32 GB / 64 GB**，或点击「清理缓存并回收空间」自动清空 `npm / pip / uv` 缓存并执行 `fstrim`。
   - **最大活跃 CLI**：默认 `4`，可调节 `1–8`；超过 `8` 自动进入 **Unrestricted（不限制）**模式。

---

### 3.3 日常使用指引

1. **准备代码仓库**：
   - 新建会话时可直接点击 **「新建仓库」**在 `Workspaces/` 下初始化 Git 仓库；
   - 也可打开 iOS **「文件」App → 我的 iPhone / iPad → MobileCode → Workspaces**，直接拷贝或克隆现有项目目录。
2. **新建并运行会话**：
   - 点击 **新建会话（`+`）** → 选择仓库、Agent 引擎、模型 / 思考强度、初始权限档位，以及是否启用 **独立 Git Worktree**（创建分支 `mobilecode/<session>` 避免多任务互相覆盖）。
3. **高效对话与控制技巧**：
   - **实时权限切换**：输入框左下角按钮可随时切换 `审批` / `自动编辑` / `自动运行` / `完全放行`，立即对下一次工具调用生效。
   - **发送队列**：Agent 正在思考或执行工具时直接发送下一条提示词，会自动进入输入框上方的 **待发送队列**；支持对每条消息点击 **⚡ 立即插入**（中断当前回合马上执行）、**✏️ 修改** 或 **↩️ 撤回**。
   - **两段式停止**：点击停止按钮先发送温和中断（`session/cancel`）；若 CLI 无响应，再次点击强制终止其整个 `/proc` 进程树。
   - **跨引擎移交**：某家额度用尽或需要换模型审阅时，输入 `/handoff` 或在顶栏点击移交，保留当前 Worktree 与最近上下文无缝切换至其他 Agent。
   - **常用斜杠命令**：输入框键入 `/` 可快速唤出命令面板：
     - `/new` — 创建新会话
     - `/permissions` — 调整当前会话的权限模式、模型与思考强度
     - `/handoff` — 移交当前会话给其他 Agent Provider
     - `/diff` — 查看当前 Worktree 的原生代码 Diff
     - `/terminal` — 打开 Guest 交互终端
     - `/preview` — 打开检测到的 dev server 本地 Web 预览
     - `/theme` — 切换或自定义皮肤主题
     - `/settings` / `/sessions` — 打开设置或切换会话侧栏

---

### 3.4 常见问题排查

- **提示需要 JIT / 从 StikDebug 返回后未启动**：
  - 确认 **LocalDevVPN** 处于已连接状态，且 StikDebug 已启用支持 `brk #0x69` 的 UTM 脚本；确认 App 为 Debug 签名（含 `get-task-allow`）。
- **息屏较长时间后任务中断**：
  - 检查「设置 → 息屏与后台保活」中音频通道是否显示运行中，并将系统定位权限设为 **「始终」**（非「使用 App 期间」）。
- **容器内磁盘空间不足或系统依赖损坏**：
  - 先在「设置 → 独立数据盘」点击 **清理缓存并回收空间** 或在线扩容至 32 / 64 GB；
  - 若需重置系统环境，点击 **仅重置系统层**（`/data` 中的已装 CLI、登录态和 `Workspaces` 代码均保留）。
- **查看运行日志**：
  - 诊断日志保存在 App 容器的 `Library/Application Support/vm/` 目录下（`harness.log`、`console.log`、`qemu.log`），可通过以下命令从连接设备拉取排查：
    ```bash
    xcrun devicectl device copy from --device <DEVICE_UDID> \
      --domain-type appDataContainer --domain-identifier <YOUR_BUNDLE_ID> \
      --source "Library/Application Support/vm/harness.log" --destination ./harness.log
    ```

---

## 四、测试与延伸文档

### 运行宿主机单元测试
```bash
cd host && swift test
```

### 延伸文档
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — 详细分层架构、动态内存计算与三层存储规范
- [docs/PROTOCOL_SPEC.md](docs/PROTOCOL_SPEC.md) — Virtio-Serial / ACP 通信与审批协议规范
- [docs/FRONTEND_API.md](docs/FRONTEND_API.md) — SwiftUI 前端与 `MobileCodeEngine` 门面接口
- [docs/BUILD_AND_DEPLOYMENT.md](docs/BUILD_AND_DEPLOYMENT.md) — 完整交叉编译、内核与签名构建说明
- [docs/PROGRESS.md](docs/PROGRESS.md) — 开发迭代历程、真机验证记录与已知问题
