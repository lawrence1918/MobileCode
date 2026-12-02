# MobileCode 构建、打包与 iOS 自签部署指南

本文档覆盖 Layer 1 镜像预烘焙、静态库交叉编译（`libqemu-system-aarch64.a` 与 `libgit2.a`）、Xcode 工程配置、Entitlements 注入以及 iOS 26+ TXM / StikDebug JIT 调试流程。

---

## 1. 环境依赖（macOS Apple Silicon CI / 开发机）

| 工具 | 用途 | 安装命令 |
| --- | --- | --- |
| Xcode 16+ / Swift 6 | 编译 `MobileCodeCore` 与 iOS App | App Store / Apple Developer |
| Go 1.22+ | 交叉编译静态 `linux/arm64` PID 1 守护进程 | `brew install go` |
| Docker Desktop / OrbStack | 构建 `debian:bookworm-slim` (arm64) 根文件系统 | 官网或 `brew install --cask orbstack` |
| `qemu-img` | 导出并 zstd 压缩 QCOW2 v3 基础镜像 | `brew install qemu` |
| `e2fsprogs` | 无 root 权限直接从目录打包 ext4 (`mke2fs -d`) | `brew install e2fsprogs` |
| `ninja`, `meson`, `cmake` | 交叉编译裁剪版 `libqemu` 与 `libgit2` | `brew install ninja meson cmake pkg-config` |

---

## 2. 构建 Layer 1：PID 1 二进制与 Debian ARM64 基础镜像

### 2.1 单独编译并测试 Go PID 1 与 Approval Hook

```bash
# 1. 运行 Go 单元测试（启用数据竞争检测器）
cd guest/pid1
go test -v -race ./...

# 2. 交叉编译 linux/arm64 零依赖静态 ELF（输出至 dist/guest-bin/）
cd ../..
./scripts/build-guest.sh
```

产物体积参考：`mobilecode-init` ~3.3 MB、`mobilecode-hook` ~3.0 MB。

### 2.2 一键烘焙 `base-debian-arm64.qcow2`（目标 < 150MB）

```bash
./guest/image/bake-image.sh
```

脚本执行步骤：
1. 使用 Docker Buildx (`--platform linux/arm64`) 构建 `guest/image/Dockerfile`，预装 Node.js 22 LTS、`git`、`ripgrep`、`python3`、`uv`、`@anthropic-ai/claude-code`、`@openai/codex`、`opencode-ai` 及静态 `mobilecode-init` / `mobilecode-hook`。
2. 导出 rootfs 并打包无日志精简 ext4 镜像。
3. 转换为 zstd 压缩的 `dist/base-debian-arm64.qcow2`（超出 150MB 预算自动报错）。
4. 同时生成初始 `dist/user-overlay.qcow2`（注：iOS App 运行时也可通过 `CQEMUBridge` 的 `mc_qcow2_create_overlay` 随时本地重建，无需打包大体积覆盖层）。

### 2.3 ARM64 Linux 内核要求（`Image`）

内核需开启以下配置项（可直接采用 Debian/Alpine arm64 virt 内核或精简自编译 6.6 LTS）：
- `CONFIG_VIRTIO_PCI=y`、`CONFIG_VIRTIO_BLK=y`、`CONFIG_VIRTIO_NET=y`
- `CONFIG_VIRTIO_CONSOLE=y`（提供 `/dev/vport0p1`, `/dev/vport0p2`）
- `CONFIG_NET_9P=y`、`CONFIG_NET_9P_VIRTIO=y`、`CONFIG_9P_FS=y`（Virtio-9P 零拷贝共享 `/workspace`）
- `CONFIG_ZRAM=y`、`CONFIG_ZRAM_DEF_COMP_ZSTD=y`、`CONFIG_SWAP=y`（50% RAM 压缩交换区）
- `CONFIG_EXT4_FS=y`

---

## 3. 构建 Layer 2 & 4 原生静态库（iOS ARM64）

### 3.1 交叉编译裁剪版 `libqemu-system-aarch64.a`

```bash
./scripts/build-libqemu-ios.sh
```

脚本已关闭所有桌面图形、音频、USB、非 ARM64 架构目标，仅保留：
- `aarch64-softmmu` + `virt` 主板
- `TCG` JIT 翻译器（ARM64→ARM64 多线程）
- `virtio-9p` (`--enable-virtfs`)、`virtio-serial`、`virtio-blk`、`virtio-net`
- `libslirp` 用户态网络栈

在 Xcode Target Build Settings 中链接 `libqemu-system-aarch64.a` 及其依赖库（`libglib-2.0.a`, `libslirp.a`, `libpixman-1.a`, `libfdt.a`）时，添加 C 预处理宏：
```text
MOBILECODE_HAS_LIBQEMU=1
```

### 3.2 链接静态 `libgit2.a`

使用 CMake 为 `iphoneos`（arm64）编译静态 `libgit2.a`（关闭 OpenSSL 改用 Apple Security/mbedTLS 或仅启用本地仓库/Worktree/Diff 特性），在 Xcode Target 的 C 预处理宏中添加：
```text
MOBILECODE_HAS_LIBGIT2=1
```
未定义该宏时（如 macOS 本地开发测试），`GitWorktreeManager` 会自动回退至 `MacOSSystemGitBackend`。

---

## 4. Xcode 工程签名、Entitlements 与 Info.plist 注入

1. **Entitlements**：将 `host/Config/MobileCode.entitlements` 合并至 iOS App Target 的 `.entitlements` 文件：
   - `get-task-allow = true`（SideStore / LiveContainer / 开发证书激活 `CS_DEBUGGED` 必备）
   - `com.apple.developer.kernel.increased-memory-limit = true`（提升前后台 Jetsam 内存上限）
   - `com.apple.developer.kernel.extended-virtual-addressing = true`
2. **Info.plist**：将 `host/Config/Info.plist.fragment` 中的键值合并至 App 的 `Info.plist`：
   - `UIFileSharingEnabled = true` 与 `LSSupportsOpeningDocumentsInPlace = true`：让用户通过 iOS 原生“文件（Files）”App 直接读写 `Documents/Workspaces`。
   - `UIBackgroundModes = ["audio", "location"]`：开启双保险后台保活权限。
   - `LSApplicationQueriesSchemes = ["stikdebug"]` 与自定义回调 Scheme `mobilecode://`：支持 StikDebug TXM JIT 握手往返。

---

## 5. 本地验证与自动化测试

```bash
# 1. Layer 1 Go PID 1 单元测试（含竞态检测）
(cd guest/pid1 && go test -v -race ./...)

# 2. Layer 2/3/4 Swift + C FFI 全量测试（macOS）
(cd host && swift test)

# 3. 验证 iOS ARM64 真机 SDK 编译通过（含 AVAudioEngine / CLLocationManager / UNUserNotificationCenter / csops）
(cd host && xcodebuild -scheme MobileCodeCore -destination 'generic/platform=iOS' build CODE_SIGNING_ALLOWED=NO)
```

---

## 6. iOS 26+ 真机 TXM JIT 联调清单（SideStore / LiveContainer + StikDebug）

1. 使用含 `get-task-allow = true` 的个人开发证书通过 SideStore 或 LiveContainer 安装 IPA，并将 `base-debian-arm64.qcow2` 与 ARM64 内核 `Image` 放入 App Bundle 或 `Application Support/vm/`。
2. 在 iOS 设备上启动 LocalDevVPN 与 StikDebug，完成当前设备的 pairing file 配对。
3. 冷启动 MobileCode App：
   - `JITActivationManager.checkAndPrepareJIT()` 通过 `csops(CS_OPS_STATUS)` 检测 `CS_DEBUGGED`。
   - 若未激活，前端展示“启用 JIT 加速”按钮并跳转 `stikdebug://enable-jit?bundle-id=...&pid=...&txm=1&callback=mobilecode://jit-ready`。
   - StikDebug 附加调试器并完成 TXM RX 内存页授权后跳回 `mobilecode://jit-ready`，`JITActivationManager` 执行 `mc_jit_prepare_txm_region` 并进入 `.ready`，随即拉起 QEMU Debian ARM64 沙盒。
