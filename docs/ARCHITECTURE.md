# MobileCode 非前端系统架构与技术白皮书

本文档详述 MobileCode（面向 iOS 自签与 JIT 环境的“原生控制面 + 本地 Debian ARM64 虚拟机执行沙盒”移动端 Vibe Coding 系统）Layer 1 至 Layer 4 非前端核心模块的代码结构、运行机制、内存预算模型与生命周期时序。

---

## 1. 代码目录总览

```text
mobilecode/
├── README.md                                  # 原始需求与架构规范
├── guest/                                     # [Layer 1] Debian ARM64 Guest OS 与 PID 1
│   ├── image/
│   │   ├── Dockerfile                         # Debian Bookworm Slim (arm64/glibc) 多阶段预烘焙镜像
│   │   └── bake-image.sh                      # Mac CI 一键导出 ext4 -> zstd QCOW2 (<150MB) 脚本
│   └── pid1/                                  # 零依赖静态 Go PID 1 守护进程 + 审批 Hook
│       ├── cmd/mobilecode-init/main.go        # PID 1 入口（无 systemd）
│       ├── cmd/mobilecode-hook/main.go        # Guest CLI 审批钩子（对接 /run/mobilecode-approval.sock）
│       └── internal/
│           ├── sysinit/                       # 虚拟文件系统挂载、50% zram、Virtio-9P、Slirp 网络、僵尸进程回收
│           ├── protocol/                      # Channel 1 4-Byte 大端长度前缀 JSON-RPC 2.0 编解码
│           ├── ptymgr/                        # Linux /dev/ptmx 原生 PTY 分配 + Channel 0 多会话路由器（带 64KB 回放环）
│           ├── procmgr/                       # 进程组隔离 (-pgid) 启停、SIGSTOP/SIGCONT 冻结唤醒、exec.run 轻执行
│           ├── telemetry/                     # /proc/meminfo、zram0/mm_stat、VmRSS、/proc/net/tcp(6) 监听端口扫描
│           └── agent/                         # Channel 0/1 双向控制循环与 Unix 审批代理
├── host/                                      # [Layer 2 / 3 / 4] Swift Package（支持 iOS 17+ 与 macOS 单测）
│   ├── Package.swift
│   ├── Config/
│   │   ├── MobileCode.entitlements            # get-task-allow / increased-memory-limit / extended-virtual-addressing
│   │   └── Info.plist.fragment                # Files App 共享、audio+location 保活、stikdebug URL Scheme
│   ├── Sources/
│   │   ├── CQEMUBridge/                       # C FFI: libqemu 包装、Darwin csops/TXM JIT、原生 QCOW2 v3 CoW 写入器
│   │   ├── CGit2Bridge/                       # C FFI: libgit2 静态库包装（Worktree 创建/清理、Working Tree Diff）
│   │   └── MobileCodeCore/
│   │       ├── Protocol/ACPProtocol.swift     # 与 Go 端完全对齐的 Channel 1 协议模型与流式帧编解码器
│   │       ├── Virtualization/                # Layer 2: QEMUVMManager, VirtioSerialBus, SlirpPortForwarder
│   │       ├── HostRuntime/                   # Layer 3: JITActivationManager, BackgroundKeepAliveManager,
│   │       │                                  #          JetsamMemoryManager, OAuthInterceptor, NotificationService
│   │       ├── ControlPlane/                  # Layer 4: AgentControlPlane, HarnessScheduler, ApprovalGateway,
│   │       │                                  #          GitWorktreeManager, ProviderHandoffCoordinator, NativeAgentEngine
│   │       └── Facade/MobileCodeEngine.swift  # 面向 SwiftUI 前端的统一聚合门面
│   └── Tests/MobileCodeCoreTests/             # Layer 2/3/4 单元测试与集成测试
├── scripts/
│   ├── build-guest.sh                         # 交叉编译 linux/arm64 静态 Go 二进制
│   └── build-libqemu-ios.sh                   # 交叉编译裁剪版 iOS libqemu-system-aarch64.a
└── docs/
    ├── ARCHITECTURE.md                        # 本文档
    ├── FRONTEND_API.md                        # SwiftUI 前端完整接口手册与接入示例
    ├── PROTOCOL_SPEC.md                       # Channel 0/1 通信协议与 JSON-RPC/ACP 规范
    └── BUILD_AND_DEPLOYMENT.md                # 镜像构建、libqemu/libgit2 静态链接与自签调试指南
```

---

## 2. 分层技术细节

### 2.1 Layer 1：Debian ARM64 虚拟机、CoW 镜像分层与轻量 PID 1

1. **原生 glibc 兼容性与体积控制（`< 150MB`）**
   - `guest/image/Dockerfile` 基于 `--platform=linux/arm64 debian:bookworm-slim`，完整保留 glibc ABI，确保 `@anthropic-ai/claude-code`、`@openai/codex`、`opencode-ai`、Node.js 22 LTS、`ripgrep`、`python3`/`uv` 零修改运行。
   - 剔除 `systemd`、man pages、docs、locales 与 apt/npm 缓存；`bake-image.sh` 使用 `mke2fs -t ext4 -O "^has_journal"` + `qemu-img convert -c -o compression_type=zstd,compat=1.1` 压制只读底层镜像 `base-debian-arm64.qcow2`。
2. **iOS 端无 `fork/exec` 原生 CoW Overlay 重置**
   - iOS 沙盒禁止调用外部 `qemu-img` 可执行文件。为此我们在 `CQEMUBridge/src/qcow2_overlay.c` 中实现了 100% 符合 QEMU QCOW2 v3 规范的纯 C 覆盖层生成器（`mc_qcow2_create_overlay`）：
     - 读取 `base-debian-arm64.qcow2` 的 `cluster_bits` 与 `virtual_size_bytes`。
     - 构造 Cluster 0（104 字节 v3 Header + Backing Format 扩展头 `0xE2792ACA="qcow2"` + Backing File Path）、Cluster 1（Refcount Table）、Cluster 2（Refcount Block 0，标记元数据簇引用计数为 1）以及全零 L1 Table（使所有读取按 CoW 回退至只读底层镜像）。
     - `QEMUVMManager.resetSandboxOverlay()` 可在毫秒级完成一键沙盒重置（清空 `~/.claude` / `~/.codex` / 全局缓存），且**完全不触碰** `Documents/Workspaces` 中的用户代码仓库。
3. **无 systemd 极简 PID 1（`mobilecode-init`）**
   - 静态编译（`CGO_ENABLED=0`，无第三方依赖，体积 ~3.3 MB），开机直接接管内核 `init=/sbin/mobilecode-init`：
     - 挂载 `/proc`, `/sys`, `/dev`, `/dev/pts`, `/run`, `/tmp`。
     - 读取 `/proc/meminfo` 计算总内存的 **50%**，自动初始化 `/dev/zram0`（优先 `zstd`，回退 `lz4`/`lzo`）并设置 `swappiness=100`，将 `npm install`/编译器的内存尖峰压缩消化在 VM 内部，避免拉高 iOS 宿主进程物理 RSS。
     - 挂载 Virtio-9P 宿主机共享目录：`mount -t 9p -o trans=virtio,version=9p2000.L,cache=mmap,msize=131072 workspace /workspace`。
     - 配置 Slirp 默认网络（`eth0: 10.0.2.15/24`, gw `10.0.2.2`, dns `10.0.2.3`）并启动 `SIGCHLD` 僵尸进程回收循环。
     - 每个 Harness 启动时通过 `Setsid`/`Setpgid` 放入独立进程组，确保 `SIGSTOP`/`SIGCONT`/`SIGTERM` 作用于 `-pgid` 整个进程树（包括 Node.js 派生的子 Shell 与构建进程）。

---

### 2.2 Layer 2：QEMU TCG 虚拟化与双通道通信总线

- **同构 ARM64→ARM64 JIT 参数（`mc_qemu_build_argv`）**：
  - `-M virt,highmem=off`（当虚拟机内存 `<= 3072 MB`）；当内存 `> 3072 MB` 时自动切换为 `-M virt`（开启 `highmem`，避免 QEMU `mach-virt` 3 GiB 地址上限）
  - `-accel tcg,thread=multi,tb-size=64` + `-cpu max`
  - `-m <384..4096>`：启动时由宿主根据当前 iOS 进程 Jetsam 内存上限按公式动态初始化——**`虚拟机内存 ≈（进程上限 − 约 500 MB 固定开销）× 0.6`**（按 64 MB 向下取整，C/Swift 层共同钳位至 `384–4096 MB`，无法探测进程上限时回退 `512 MB`；典型值：1400 MB 上限 → 512 MB、3000 MB 上限 → 1472 MB、5000 MB 上限 → 2688 MB、9000 MB 上限 → 4096 MB）
  - `-fsdev local,id=ws0,path=<Documents/Workspaces>,security_model=mapped-xattr` + `-device virtio-9p-pci,fsdev=ws0,mount_tag=workspace`
  - `-device virtio-serial-pci,id=vserial0` 挂载双串口：
    - `nr=1` (`org.mobilecode.pty` -> `/dev/vport0p1`)：裸 PTY 字节流
    - `nr=2` (`org.mobilecode.acp` -> `/dev/vport0p2`)：4 字节大端长度前缀 JSON-RPC 2.0 / ACP 控制帧
  - `-netdev user,id=net0` + `-qmp unix:<qmp.sock>,server=on,wait=off`：支持通过 QMP HMP 动态下发 `hostfwd_add` / `hostfwd_remove`。
- **可测试性设计**：
  - 链接真实静态库时通过 `-DMOBILECODE_HAS_LIBQEMU=1` 启用 `qemu_init` / `qemu_main_loop` / `qemu_cleanup`。
  - 未链接 `libqemu.a` 时（macOS CI 与单元测试），`mc_qemu_start` 自动创建真实 POSIX `AF_UNIX` `socketpair`，供 `VirtioSerialBus` 与测试桩进行全双工字节流与 RPC 验证。

---

### 2.3 Layer 3：iOS 宿主权限、TXM JIT 激活与全天候保活

1. **iOS 26+ TXM JIT 状态机（`JITActivationManager` + `jit_bridge.c`）**
   ```text
   idle -> checking --(csops CS_DEBUGGED == 0)--> needsStikDebugActivation(stikdebug://...)
                                                        | (App open StikDebug + LocalDevVPN)
                                                        v
                                                 awaitingHandshakeReturn
                                                        | (App returns foreground / callback URL)
                                                        v
                    --(csops CS_DEBUGGED == 1)--> preparingTXMRegion (JIT26PrepareRegion mmap)
                                                        |
                                                        v
                                                     ready -> 解锁 QEMU VM 初始化
   ```
2. **双保险抗打断后台保活（`BackgroundKeepAliveManager`）**
   - **主力通道**：`AVAudioSession(.playback, options: [.mixWithOthers])` + `AVAudioEngine` + `AVAudioSourceNode`（8kHz 单声道全零 Silent PCM，`outputVolume = 0.0`）。
   - **防中断兜底**：同步启用 `CLLocationManager`（`kCLLocationAccuracyThreeKilometers` + `distanceFilter = CLLocationDistanceMax` + `allowsBackgroundLocationUpdates = true`），仅依赖基站定位，近乎零耗电。
   - **中断切换**：当电话/刷视频触发音频中断（`handleAudioInterruptionBegan`）时，仅暂停音频引擎，定位通道持续维持 `runningboardd` CPU 时间片；音频中断结束（`handleAudioInterruptionEnded`）后自动恢复静默 PCM。
3. **Jetsam 退后台瘦身（`JetsamMemoryManager`）**
   - 结合 Mach `task_info(TASK_VM_INFO).phys_footprint`、`os_proc_available_memory()` 与 Guest 周期推送的 `guest.telemetry`。
   - `handleSceneDidEnterBackground()` 立即回调前端 `FrontendMemorySlimmingDelegate` 销毁 `WKWebView` 预览实例并暂停终端 Metal 渲染，进入 Headless QEMU 模式。
   - 监听 `DispatchSource.makeMemoryPressureSource([.warning, .critical])`，在系统发出临界内存告警时触发 `HarnessScheduler.handleMemoryPressure(.critical)` 自动回收冻结进程。
4. **OAuth 实时拦截桥接（`OAuthInterceptor`）**
   - 持续消费 Channel 0 裸 PTY 字节流：剥离 ANSI CSI/OSC 转义码、跨分片行缓冲（防止长 URL 被分片截断）、30 秒去重。
   - 正则提取包含 `localhost:<port>` / `127.0.0.1:<port>` 回调参数的 `https://...` 授权链接（支持 Claude/OpenAI/Gemini/GitHub 等）。
   - 自动调用 `SlirpPortForwarder` 临时映射该回调端口 -> 通过 `WebAuthenticationPresenter` 唤起原生 `ASWebAuthenticationSession` -> 将回调 Query 改写转发至 `http://127.0.0.1:<hostPort><path>?<query>` 送回容器内 CLI，完成后自动回收临时端口规则。

---

### 2.4 Layer 4：t3code 控制面与混合 Agent 编排引擎

1. **控制面与执行面分离 + 跨供应商无缝移交（`AgentControlPlane` & `ProviderHandoffCoordinator`）**
   - 会话（`AgentSession`）归属于宿主控制面，持有唯一 `sessionID`、规范化对话历史（`[CanonicalMessage]`）、独立 Git Worktree 路径与分支，不绑定任何单一厂商 CLI。
   - 调用 `handoffSession(_:to:targetModelID:note:)` 时：
     1. 优雅停止旧厂商的 Guest CLI 进程（文件与对话历史完整保留）。
     2. 零拷贝读取当前 Worktree 的结构化 `FileDiff` 摘要。
     3. 生成包含近期对话、分支、修改文件清单与交接指令的 `HandoffContextPacket`，写入 Worktree 根目录 `.mobilecode-handoff.md`（Guest 端即时可见）。
     4. 追加 `ProviderHandoffRecord` 并启动新厂商 Harness（如 Codex → Claude Code → OpenCode/Gemini → Swift Native API），实现同一会话无缝跨训练方续跑。
2. **限定进程 Harness 调度器（`HarnessScheduler`）与内存预警模型**
   - 默认 `maxActiveHarnesses = 4`；用户可动态调整为 `1–8`，设置超过 `8`（或 `0`）时自动进入 **Unrestricted（不限制）** 模式（不再自动冻结旧会话）。
   - 内存估算公式：
     - `baseOSMB = 45MB`
     - 单重型 CLI 峰值估算：`claude-code ≈ 190MB`、`codex ≈ 170MB`、`opencode ≈ 110MB`、`native-api ≈ 15MB`
     - 风险分级按当前动态 `vmMemoryLimitMB`（`384–4096 MB`）实时计算：
       - `safe`：有限上限下预计峰值 ≤ 75% VM RAM
       - `caution`：预计峰值处于 75%–100% VM RAM，或处于 Unrestricted 不限制模式且当前活跃占用 ≤ VM RAM
       - `danger`：预计峰值超过 `vmMemoryLimitMB`（高负载时可能触发 OOM/Jetsam）
   - 当用户激活超过 `maxActiveHarnesses` 的会话时，按 LRU 顺序在启动新进程**之前**先对旧进程发送 `process.freeze`（`SIGSTOP`）或 `process.kill`（`SIGTERM`），杜绝双进程瞬间叠加触发 OOM。
3. **Git Worktree 隔离与零拷贝 Diff（`GitWorktreeManager` + `CGit2Bridge`）**
   - 每个并发任务在 `<Documents/Workspaces>/.worktrees/<repo>-<taskID>` 下创建独立分支 `mobilecode/<taskID>`。
   - iOS 生产环境走静态链接 `libgit2`（无 `fork/exec`），macOS 单测自动回退至 `/usr/bin/git`；统一输出 `FileDiff` / `DiffHunk` / `DiffLine` 供前端原生 Diff 审阅器直接渲染。
4. **高危操作审批网关（`ApprovalGateway`）**
   - 支持三种安全级别：`supervised`（逐条审批）、`balanced`（只读/测试命令自动放行，写入与中高危审批）、`autoAccept`（常规自动放行，但对 `rm -rf /`、`dd`、`mkfs`、`curl | sh` 等 `critical` 级灾难指令**强制拦截审批**）。
   - 退入后台期间收到待审批请求时，自动通过 `UNUserNotificationCenter` 发送带 Approve/Deny 按钮的本地推送召回用户。
5. **零容器开销 Swift 原生 API 兜底引擎（`NativeAgentEngine`）**
   - 宿主端原生实现多轮 Tool-Use 循环（支持 OpenRouter、DeepSeek、Gemini OpenAI 兼容端点，并可通过 `NativeLLMTransport` 协议无缝接入端侧 MLX Swift 模型）。
   - `read_file` / `write_file` / `list_files` 直接零拷贝读写宿主机 `Documents/Workspaces`；`run_shell` 通过 Channel 1 `exec.run` 直达 PID 1 执行单次命令，完全免去启动 Node.js 进程的内存开销。

---

## 3. 核心运行生命周期时序

```mermaid
sequenceDiagram
    participant UI as SwiftUI 前端
    participant L4 as Layer 4 控制面
    participant L3 as Layer 3 iOS 运行时
    participant L2 as Layer 2 QEMU/Bus
    participant L1 as Layer 1 Debian PID 1

    Note over UI,L1: 1. 冷启动与 JIT 握手
    UI->>L3: coldStart() -> JITActivationManager.checkAndPrepareJIT()
    alt CS_DEBUGGED 未激活
        L3-->>UI: .needsStikDebugActivation(stikdebug://...)
        UI->>L3: 跳转 StikDebug 并返回 -> handleWillEnterForeground()
    end
    L3->>L3: mc_jit_prepare_txm_region(64MB) -> .ready
    L3->>L2: QEMUVMManager.start() (CoW overlay + Virtio-9P)
    L2->>L1: 启动 Linux ARM64 + /sbin/mobilecode-init
    L1-->>L2: Channel 1: guest.ready (<2s, zram 50% ready)
    L2-->>UI: VMState = .running

    Note over UI,L1: 2. 任务发起、Worktree 隔离与审批
    UI->>L4: createSession(repo, provider: .claudeCode)
    L4->>L4: GitWorktreeManager 创建 .worktrees/<task>
    UI->>L4: activateSession(id)
    L4->>L1: (如超限) process.freeze(旧会话) -> process.spawn(新会话)
    L1-->>L4: Channel 1 Request: approval.request (高危 Shell)
    L4-->>UI: PendingApproval 卡片 / 后台本地推送
    UI->>L4: approvals.resolve(approved: true)
    L4-->>L1: Channel 1 Response: {approved: true}

    Note over UI,L1: 3. 退后台长时构建与保活
    UI->>L3: handleDidEnterBackground()
    L3->>UI: releaseWebViewPreviews() + pauseTerminalMetalRendering()
    L3->>L3: 启动 Silent PCM (8kHz) + 3km 基站定位双保险
    L1-->>L4: 任务完成 (process.exited) -> UNUserNotificationCenter 召回用户
```
