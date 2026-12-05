**English** | [简体中文](#简体中文)

**MobileCode v@VERSION@**: a local Debian ARM64 VM plus a native SwiftUI multi-agent coding workbench for iPhone / iPad. Every file below is built from source by [GitHub Actions](https://github.com/lawrence1918/MobileCode/actions/workflows/release.yml). **Using these prebuilt files is the recommended way to install.**

### What's New in v@VERSION@

- **Config-file Relay Support (All 5 CLIs)**: Connect Claude Code, Codex, Antigravity (`agy`), OpenCode, and DeepSeek Harness (`dsh`) through custom API relays purely via each CLI's native config files (no local proxy daemon). Only **Base URL** and **API Key** are required; URL normalization and protocol detection happen automatically, with collapsible **Advanced Options** for manual overrides.
- **Full Relay Model Discovery & Searchable Picker**: Automatically probes relay endpoints (`/v1/models`, `/v1beta/models`) and lists all supported models in a searchable model picker across new sessions, handoffs, and active sessions.
- **Codex Live Model Switching**: Fixed Codex CLI (`codex app-server`) model argument translation and live model switching.
- **Antigravity Collapsible Tool Calls**: Normalized multi-line shell tool calls from `agy` so every step collapses cleanly into a single row and expands on tap, matching all other agents.

### Assets

| File | What it is |
| --- | --- |
| `MobileCode-@VERSION@.ipa` | The app, with the QEMU engine, guest kernel and Debian base image embedded. Ad-hoc signed (with `get-task-allow` and `increased-memory-limit` entitlements); sideload it with your own Apple ID. |
| `dsh-linux-arm64-@DSH_VERSION@.tar.gz` | Offline DeepSeek Harness (`dsh`) bundle with its own Node.js runtime. Import it in the app under **Settings → Agent Harness → Import archive** if you can't install `dsh` online. |
| `Image`, `kernel.config` | Linux @KERNEL_VERSION@ ARM64 guest kernel and its config. Already inside the IPA; provided for reference and custom builds. |
| `base-debian-arm64.qcow2` | Debian Bookworm Slim ARM64 base image (zstd QCOW2). Already inside the IPA; provided for reference and custom builds. |
| `SHA256SUMS.txt` | Checksums for all of the above. |

### Install

1. Install **SideStore** / **AltStore** (or use **LiveContainer**) on your iPhone / iPad, then install `MobileCode-@VERSION@.ipa` with it.
2. For full-speed JIT, install **StikDebug** and **LocalDevVPN**, and enable StikDebug's UTM (`brk #0x69`) script for MobileCode. Without JIT you can still use **Native API Only** mode.
3. Open MobileCode → **Settings → Agent Harness** to install and sign in (or configure a Relay) for Claude Code, Codex, agy, OpenCode or dsh.

Notes:
- Free Apple IDs re-sign every 7 days (SideStore / AltStore refresh it for you).
- `increased-memory-limit` only takes effect if your signing App ID has it enabled (paid account, or [GetMoreRam](https://github.com/hugeBlack/GetMoreRam)); otherwise the VM simply gets less RAM.
- The QEMU frameworks are UTM's prebuilt iOS build (QEMU is GPL-2.0, source: https://github.com/utmapp/qemu).

---

### 简体中文

**MobileCode v@VERSION@**：在 iPhone / iPad 上运行的本地 Debian ARM64 虚拟机 + 原生 SwiftUI 多 Agent 编码工作台。以下文件全部由 [GitHub Actions](https://github.com/lawrence1918/MobileCode/actions/workflows/release.yml) 从源码编译，**推荐直接使用这些预编译文件安装**。

#### v@VERSION@ 更新内容

- **中转站支持（纯配置文件方式，覆盖全部 5 个 Agent）**：支持为 Claude Code、Codex、Antigravity（`agy`）、OpenCode、DeepSeek Harness（`dsh`）配置 API 中转站，与「登录」并列展示；仅通过修改各 CLI 原生配置文件实现，无需本地代理。只需填写 **Base URL** 与 **API Key**，自动完成地址规范化与协议推断，并支持展开「高级选项」手动指定协议或参数。
- **完整模型列表与可搜索选择器**：自动探测中转站 `/v1/models`、`/v1beta/models` 并将全部可用模型接入新建会话、切换 Agent 与会话内模型切换，支持搜索筛选。
- **Codex 模型切换修复**：修复 Codex（`codex app-server`）启动参数与会话内实时切换模型的问题。
- **Antigravity 操作过程折叠修复**：规范化 `agy` 多行 Shell 工具调用标题与详情，与其他 Agent 一致默认折叠为单行，点击展开查看完整脚本与输出。

| 文件 | 说明 |
| --- | --- |
| `MobileCode-@VERSION@.ipa` | App 本体，已内置 QEMU 引擎、Linux 内核与 Debian 基础镜像；ad-hoc 签名（含 `get-task-allow` 与 `increased-memory-limit`），用你自己的 Apple ID 侧载即可 |
| `dsh-linux-arm64-@DSH_VERSION@.tar.gz` | DeepSeek Harness（`dsh`）离线安装包（自带 Node.js），无法在线安装时在 **设置 → Agent Harness → 导入压缩包** 中导入 |
| `Image`、`kernel.config` | Linux @KERNEL_VERSION@ ARM64 客体内核及配置，IPA 已内置，供参考或自行构建使用 |
| `base-debian-arm64.qcow2` | Debian Bookworm Slim ARM64 基础镜像（zstd QCOW2），IPA 已内置，供参考或自行构建使用 |
| `SHA256SUMS.txt` | 以上文件的校验和 |

安装步骤：
1. 在设备上安装 **SideStore / AltStore**（或使用 **LiveContainer**），用它安装 `MobileCode-@VERSION@.ipa`。
2. 如需全速 JIT，安装 **StikDebug** 与 **LocalDevVPN**，并在 StikDebug 中为 MobileCode 启用 UTM（`brk #0x69`）脚本；不开 JIT 也可使用 **仅用 Native API** 模式。
3. 打开 MobileCode → **设置 → Agent Harness**，安装并登录或配置中转站：Claude Code / Codex / agy / OpenCode / dsh。

说明：免费 Apple ID 签名 7 天有效（SideStore / AltStore 会自动续签）；`increased-memory-limit` 仅在你的签名 App ID 已开启时生效（付费账号或 [GetMoreRam](https://github.com/hugeBlack/GetMoreRam)），否则虚拟机内存会自动下调。QEMU 框架来自 UTM 的 iOS 预编译版本（QEMU 为 GPL-2.0，源码见 https://github.com/utmapp/qemu）。
