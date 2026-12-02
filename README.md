<div align="center">

**English** | [简体中文](README.zh-CN.md)

</div>

# MobileCode

<p align="center">
  <a href="https://github.com/lawrence1918/MobileCode/releases/latest"><img alt="Release" src="https://img.shields.io/github/v/release/lawrence1918/MobileCode?label=release"></a>
  <a href="https://github.com/lawrence1918/MobileCode/actions/workflows/release.yml"><img alt="Build" src="https://github.com/lawrence1918/MobileCode/actions/workflows/release.yml/badge.svg"></a>
</p>

> **A local Debian ARM64 virtual machine + native SwiftUI multi-agent coding workbench for iOS / iPadOS**
>
> Run the official **Claude Code, Codex, Antigravity CLI (`agy`), OpenCode and DSH (`dsh`)** together with a full Linux ARM64 toolchain (Node.js / Git / Python / uv / ripgrep) directly on your iPhone or iPad. A native control plane, real-time permission approvals, Git worktree isolation, a send queue and screen-off background keep-alive make true cloud-free vibe coding on mobile possible.

## Demo

https://github.com/user-attachments/assets/6c7c6492-de10-4e00-9c94-8b2702e55779

> If the player doesn't load, [download the demo video](docs/media/MobileCode.mp4).

---

## Key Features

- **Native glibc Linux sandbox**: a trimmed Debian Bookworm Slim (ARM64) with a custom Go PID 1 (no `systemd`, ~45 MB base memory), running the official Node.js / Rust agent CLIs at near-native speed on QEMU with multi-threaded TCG JIT.
- **Three-tier storage (system / data / code separated)**:
  - `/dev/vda`: read-only base image + copy-on-write system overlay (4 GiB); the system layer can be reset without losing anything else.
  - `/dev/vdb` → `/data`: a dedicated sparse ext4 data disk on APFS (16 GB by default, only uses what you write), with **online resizing (8 / 16 / 32 / 64 GB)** and **`fstrim` space reclamation**. It persists all 5 agent CLIs, login credentials and `pip/uv/npm` caches.
  - `/workspace`: zero-copy Virtio-9P mount of iOS `Documents/Workspaces` — edit code straight from the iOS Files app, sharing the same physical files with the built-in native Diff / image viewers.
- **Dynamic VM memory and zram**: VM RAM is computed at launch from the current iOS process Jetsam limit, and a `zram` compressed swap of 50% capacity is mounted automatically to absorb compile and package-install spikes.
- **Unified multi-agent control plane (ACP + t3code style)**:
  - Supports **Claude Code / Codex / Antigravity (`agy`) / OpenCode / DSH** (ACP JSON-RPC), a **Native Swift API** mode (talks directly to OpenAI / Anthropic / OpenRouter / DeepSeek with zero container overhead) and an **Interactive Shell**.
  - **Four live permission levels**: `Approval required` / `Auto-accept edits` / `Auto` / `Full access`, switchable at any time from the bottom of the chat input without restarting the agent.
  - **Seamless cross-engine handoff**: within the same session and Git worktree, a `.mobilecode-handoff.md` is generated so a task can be handed to another provider in one tap.
  - **Send queue**: keep typing while the agent works and messages are queued automatically; each can be **withdrawn, edited inline, or ⚡ sent immediately by interrupting the current turn**.
  - **Concurrency and persistence**: **4** active sessions by default (adjustable `1–8`; above `8` it switches to **Unrestricted**). Session history survives app restarts; turns can run for unlimited time (no hard timeout) and real `/proc` process trees are cleaned up.
- **Dual screen-off keep-alive**: a pre-warmed ultra-low-level (`-90 dBFS`) looping silent audio track plus an iOS 17+ `CLBackgroundActivitySession` with 3 km cell-tower-level location as a fallback. Tested to keep running for 30+ minutes with the screen off on both iPhone and iPad.
- **Adaptive UI, skins and bilingual interface**: iPad split view / iPhone floating full-screen media cards, built-in terminal, unified diff, local web preview (`WKWebView`), an opencode-compatible skin system, and live switching between **Simplified Chinese / English / Follow system**.

---

## 1. App Architecture

### 1.1 Four-layer overview

```text
+---------------------------------------------------------------------------------------+
| Layer 4: SwiftUI control plane & multi-agent orchestration                            |
|          (MobileCodeUI + MobileCodeCore/ControlPlane)                                 |
|  [Sessions & persistence] [Send queue] [4 permission levels] [Worktree & Diff]        |
|  [Handoff] [Native API]                                                               |
+-------------------------------------------^-------------------------------------------+
                                            | ACP JSON-RPC (:47200) / Virtio-Serial / 9P
+-------------------------------------------v-------------------------------------------+
| Layer 3: iOS host bridging & survival (MobileCodeCore/HostRuntime & Harness)          |
|  [iOS 26+ TXM/StikDebug JIT] [Audio + location keep-alive] [Jetsam trimming]          |
|  [OAuth bridge] [Keychain]                                                            |
+-------------------------------------------^-------------------------------------------+
                                            | C FFI (CQEMUBridge -> libqemu-aarch64)
+-------------------------------------------v-------------------------------------------+
| Layer 2: QEMU TCG virtualization & communication bus (MobileCodeCore/Virtualization)  |
|  [ARM64->ARM64 multi-threaded TCG JIT] [Virtio-9P] [Virtio-Serial x2]                 |
|  [Virtio-Blk x2] [Slirp]                                                              |
+-------------------------------------------^-------------------------------------------+
                                            | Hardware virtualization boundary
+-------------------------------------------v-------------------------------------------+
| Layer 1: Pre-baked Debian ARM64 VM sandbox (Guest OS)                                 |
|  [Debian Bookworm Slim (glibc)] [Go PID 1: mobilecode-init] [50% zram]                |
|  [vda: Base QCOW2 + Overlay] [vdb: /data sparse data disk] [/workspace: 9P share]     |
|  [ACP Bridge] [Claude Code / Codex / agy / OpenCode / dsh / Node / Git / Python / uv] |
+---------------------------------------------------------------------------------------+
```

### 1.2 Layer details

#### Layer 1: Debian ARM64 VM, PID 1 and three-tier storage
- **Why Debian Bookworm Slim (glibc)**: unlike Alpine (musl), a native glibc environment runs every official prebuilt ARM64 binary (Node.js, Rust, Python wheels, official agent CLIs) without dynamic-linking compatibility issues.
- **Minimal Go PID 1 (`guest/pid1/mobilecode-init`)**: no `systemd`. Within 2 seconds of boot it mounts `/proc`/`/sys`/`/dev`, `/workspace` (9P) and `/data` (journaled ext4), migrates the `/root` symlink, initializes `zram` and configures networking. Resident memory stays around ~45 MB.
- **Three-tier storage**:
  | Device / mount | Host file | Default size | Purpose |
  | --- | --- | --- | --- |
  | `/dev/vda` → `/` | `base-debian-arm64.qcow2` + `user-overlay.qcow2` | 4 GiB (base image ~162 MB compressed) | Debian system layer and read-only base packages; the system layer alone can be reset without losing CLIs or code |
  | `/dev/vdb` → `/data` | `Application Support/vm/user-data.img` | 16 GB sparse raw ext4 (expandable online to 32 / 64 GB) | Holds the 5 agent CLIs, credentials (`.claude`/`.codex`/`.config`, …) and package caches; APFS allocates on demand; one tap to clear caches + `fstrim` |
  | Virtio-9P → `/workspace` | `Documents/Workspaces/` | Shared device storage | Code repositories and Git worktrees, zero-copy with the iOS Files app |
- **Dynamic memory formula**: at launch the current iOS process Jetsam limit `processLimitMB` is read and VM RAM is allocated as:
  $$\text{VM RAM} = \mathrm{clamp}_{[384,\,4096]}\!\left(\left\lfloor\frac{(\text{processLimitMB} - 500) \times 0.6}{64}\right\rfloor \times 64\right)\text{ MB}$$
  When VM memory exceeds `3072 MB`, QEMU `-M virt,highmem=on` is enabled automatically; a `zram` compressed swap of 50% capacity is created inside the guest.

#### Layer 2: QEMU TCG virtualization and communication bus
- **Embedded engine**: links UTM's prebuilt `qemu-aarch64-softmmu.framework` and its `@rpath` dependencies via `app/Vendor/QEMU/Frameworks`; `host/Sources/CQEMUBridge` provides the C bridge (including the `mc_qemu_block_resize` online-resize API).
- **Same-architecture multi-threaded JIT**: `-accel tcg,thread=multi -cpu max`; with host JIT permission, ARM64 guest instructions are translated to native ARM64 machine code on the fly.
- **Communication bus**:
  - **Virtio-9P**: mounts `Documents/Workspaces` at `/workspace`.
  - **Virtio-Serial channel 0 (`/dev/vport0p1`)**: raw interactive PTY byte stream driving the built-in terminal view.
  - **Virtio-Serial channel 1 (`/dev/vport0p2`)**: structured JSON-RPC 2.0 control bus for command execution, process-tree termination, approval hooks, memory telemetry and heartbeats.
  - **Slirp user-mode networking + dynamic port forwarding**: forwards the guest ACP bridge (default `47200`), dev-server ports (e.g. `localhost:3000` / `5173` to the built-in `WKWebView` preview) and OAuth local callback ports.

#### Layer 3: iOS host entitlements, TXM JIT and dual screen-off keep-alive
- **Entitlements**:
  - `get-task-allow = true` (injected automatically by Debug signing; enables JIT page mapping).
  - `com.apple.developer.kernel.increased-memory-limit = true` (raises the foreground/background Jetsam memory limit).
- **iOS 26+ TXM JIT state machine**: detects the `CS_DEBUGGED` flag on cold launch; if not active, guides the user to `stikdebug://` (with LocalDevVPN and the `brk #0x69` script). After `JIT26PrepareRegion` pre-authorization it returns automatically and starts QEMU.
- **Dual screen-off / background keep-alive**:
  1. **Primary channel (silent audio)**: right after the VM starts, an `AVAudioPlayer` is pre-warmed in the foreground playing a 44.1 kHz ultra-low-level (`-90 dBFS`) looping WAV (`.playback` + `.mixWithOthers`), so the app stays active the moment the screen locks or it goes to the background. It recovers automatically after audio interruptions (calls / media playback), route changes and media-service resets.
  2. **Fallback channel (low-power location)**: iOS 17+ `CLBackgroundActivitySession` with `CLLocationManager` (`kCLLocationAccuracyThreeKilometers`, cell-tower-level only, very low power) prevents `runningboardd` from suspending the process even if the audio session is taken over by the system.
  3. **Memory trimming on backgrounding**: at `sceneDidEnterBackground`, `beginBackgroundTask` protects the transition and non-essential `WKWebView` resources are released to minimize host RSS.
- **Seamless OAuth bridging**: watches guest CLI output for `https://...` authorization links and local loopback ports, launches `ASWebAuthenticationSession` to complete login and forwards the callback back into the container.

#### Layer 4: Swift control plane and multi-agent orchestration
- **Unified ACP bridge**: `/run/mobilecode-acp-bridge.mjs` runs inside the container and normalizes each agent CLI's tool calls, thinking stream, plan list, model / reasoning-effort switching and permission requests into an ACP JSON-RPC event stream consumed by Swift's `ACPSessionClient` (no hard timeout on a single `session/prompt` turn).
- **Four live permission levels (t3code style)**:
  - `approval-required`: both file writes and shell commands show an approval card.
  - `auto-accept-edits`: file edits are approved automatically; only shell commands need approval.
  - `auto`: edits and ordinary commands run automatically; high-risk operations (recursive deletes, sensitive paths) still ask.
  - `full-access`: no approvals, fully automatic.
- **Scheduling and process management**:
  - The concurrency limit defaults to `4` and is adjustable `1–8` (older CLIs are frozen with LRU `SIGSTOP` beyond the limit); above `8` it switches to `Unrestricted`, with a live memory budget bar based on the current dynamic VM RAM.
  - Two-stage interrupt: the first tap sends a graceful `session/cancel`; a second tap force-cleans the whole child process tree under `/proc` (`SIGCONT` + recursive `SIGKILL`) and releases pending approvals.
  - Session metadata and chat history are persisted in `Application Support/vm/sessions.json`, restored after restart, and the context is injected the first time a conversation continues.

### 1.3 Directory layout

```text
mobilecode/
├── .github/workflows/
│   └── release.yml             # CI: builds the VM, dsh bundle and IPA; publishes releases
├── app/
│   ├── MobileCode.xcodeproj        # iOS / iPadOS main project (with the Embed Engine build phase)
│   ├── MobileCodeApp/              # App entry point and assets (including AppIcon)
│   ├── MobileCodeUI/               # Local SwiftUI package (adaptive layout, sessions, media, skins, i18n)
│   ├── MobileCode-Info.plist       # Background modes, file sharing, URL schemes, localizations
│   ├── MobileCode.entitlements     # increased-memory-limit and other entitlements
│   └── Vendor/QEMU/Frameworks/     # UTM QEMU frameworks copied in by script (not committed)
├── host/
│   ├── Package.swift               # MobileCodeCore + CQEMUBridge Swift package
│   ├── Sources/CQEMUBridge/        # C/ObjC bridge (QEMU launch, TXM JIT, online block resize)
│   ├── Sources/MobileCodeCore/     # Virtualization / HostRuntime / ControlPlane / ACP / Harness / Facade
│   └── Tests/MobileCodeCoreTests/  # Host core unit tests (swift test)
├── guest/
│   ├── pid1/                       # Lightweight Go PID 1 (mobilecode-init) and approval hook
│   └── image/                      # Debian ARM64 base-image bake scripts and Dockerfile
├── scripts/
│   ├── vendor-qemu-ios.sh          # Import QEMU frameworks from a UTM sysroot
│   ├── build-guest.sh              # Cross-compile linux/arm64 PID 1 and hook binaries
│   ├── build-kernel.sh             # Build a trimmed ARM64 Linux 6.12 kernel
│   ├── embed-engine.sh             # Bundle kernel, image and frameworks during the Xcode build
│   ├── run-device-jit.sh           # Launch the app on a connected device with JIT from a Mac
│   ├── lldb_jit.py                 # LLDB helper for the iOS 26+ TXM brk #0x69 JIT handshake
│   └── build-dsh-bundle.sh         # Optional: build an offline dsh linux/arm64 .tar.gz bundle
└── docs/                           # Architecture, protocols, frontend API, build notes and device logs
```

---

## 2. Installation

> **Recommended: use the prebuilt files from [Releases](https://github.com/lawrence1918/MobileCode/releases/latest).** Every release is built from source by [GitHub Actions](.github/workflows/release.yml) and contains a ready-to-sideload IPA with the VM engine embedded. Building from source (2.2) is only needed if you want to modify the app.

### 2.1 Install the prebuilt release (recommended)

| Release asset | Purpose |
| --- | --- |
| `MobileCode-<version>.ipa` | The app, with the QEMU engine, Linux kernel `Image` and `base-debian-arm64.qcow2` embedded. Ad-hoc signed with `get-task-allow` + `increased-memory-limit`. |
| `dsh-linux-arm64-<version>.tar.gz` | Optional offline `dsh` bundle (with its own Node.js runtime). |
| `Image`, `kernel.config`, `base-debian-arm64.qcow2` | Guest kernel and Debian base image (already inside the IPA; for reference and custom builds). |
| `SHA256SUMS.txt` | Checksums. |

1. **Download** `MobileCode-<version>.ipa` from the [latest release](https://github.com/lawrence1918/MobileCode/releases/latest).
2. **Sideload it** with **SideStore** / **AltStore** using your own Apple ID, or import it into **LiveContainer**. A free Apple ID signature lasts 7 days; SideStore / AltStore refresh it automatically.
3. **Set up JIT** (needed for the VM to run at full speed): install **StikDebug** and **LocalDevVPN** on the device and enable StikDebug's UTM (`brk #0x69`) script for MobileCode — see [3.1](#31-launch-the-app-and-activate-jit). Without JIT you can still use **Native API Only** mode.
4. **Optional – offline `dsh`**: download `dsh-linux-arm64-<version>.tar.gz`, save it to the Files app, then import it in MobileCode under **Settings → Agent Harness → Import archive**.

> `increased-memory-limit` only takes effect if the App ID you sign with has it enabled (paid developer account, or [GetMoreRam](https://github.com/hugeBlack/GetMoreRam) for free accounts). Otherwise the VM just gets less RAM automatically.

### 2.2 Build from source (optional)

The [Build & Release workflow](.github/workflows/release.yml) runs exactly these steps in CI (`ubuntu-24.04-arm` for the kernel / image, `xcode-27` for the IPA); pushing a `v*` tag publishes a new release.

#### 2.2.1 Prerequisites

| Item | Requirement |
| --- | --- |
| **Build host** | macOS (Apple Silicon recommended) + Xcode 16+ + Command Line Tools |
| **Target device** | iPhone / iPad (arm64, ≥ 6 GB RAM recommended; iOS 17–27+, iOS 26+ needs a TXM JIT tool) |
| **QEMU engine** | UTM's official `sysroot-ios-arm64` build output (contains `qemu-aarch64-softmmu.framework`) |
| **Self-signing / JIT without a computer (recommended)** | **StikDebug** on the device (with the UTM `brk #0x69` script enabled) + **LocalDevVPN** |
| **Rebuilding the guest image / kernel (optional)** | Docker / OrbStack (`linux/arm64`) + Go 1.22+ |

#### 2.2.2 Step 1: Clone the repo and import the QEMU engine

Get the `sysroot-ios-arm64` directory from [UTM Releases / Actions](https://github.com/utmapp/UTM), then run the script to copy its QEMU frameworks into `app/Vendor/QEMU/Frameworks`:

> Shortcut: the exact frameworks used by CI are published as `qemu-ios-frameworks.zip` in the [`deps-qemu-ios`](https://github.com/lawrence1918/MobileCode/releases/tag/deps-qemu-ios) build-dependency release — unzip it into `app/Vendor/QEMU/` instead of running the script.

```bash
git clone https://github.com/lawrence1918/MobileCode.git
cd MobileCode

# Import the prebuilt QEMU 10 iOS frameworks (with iOS 26+ TXM JIT support)
./scripts/vendor-qemu-ios.sh /path/to/sysroot-ios-arm64
```

#### 2.2.3 Step 2: Prepare the Linux kernel and Debian base image

The Xcode build phase `scripts/embed-engine.sh` bundles the kernel `Image` and the base image `base-debian-arm64.qcow2` from `dist/` automatically. If `dist/` doesn't contain them yet, build them:

```bash
# 1. Cross-compile the guest PID 1 and approval hook (output: dist/guest-bin/)
./scripts/build-guest.sh

# 2. Build the trimmed ARM64 Linux 6.12 kernel (output: dist/Image)
./scripts/build-kernel.sh

# 3. Bake the Debian Bookworm Slim ARM64 QCOW2 base image (output: dist/base-debian-arm64.qcow2, ~162 MB)
./guest/image/bake-image.sh
```

> If you already have prebuilt `dist/Image` and `dist/base-debian-arm64.qcow2`, skip this step. Without them the app runs in demo mode.

#### 2.2.4 Step 3: Configure Xcode signing and entitlements

1. Open `app/MobileCode.xcodeproj` in Xcode.
2. Select the `MobileCode` target → **Signing & Capabilities**:
   - Choose your Apple Developer team (a free personal account or a paid developer account both work).
   - Change the **Bundle Identifier** to your own unique ID (e.g. `com.<your-id>.mobilecode`).
3. **About the `increased-memory-limit` entitlement**:
   - `app/MobileCode.entitlements` includes `com.apple.developer.kernel.increased-memory-limit = true` by default, raising the iOS Jetsam memory limit so the VM gets more RAM.
   - Paid accounts can tick *Increased Memory Limit* for the App ID in the Apple Developer Portal; free personal accounts can enable it with [GetMoreRam](https://github.com/hugeBlack/GetMoreRam), or, for basic testing only, temporarily remove the key from `app/MobileCode.entitlements` (VM memory then scales down to the actual limit).
   - **Build with the `Debug` configuration** — Xcode injects `get-task-allow = true` automatically, which JIT requires.

#### 2.2.5 Step 4: Build and install to iPhone / iPad

##### Option A: Install directly from Xcode
Connect your iPhone / iPad → select the device as the run destination → press **`⌘B`** to build (or **`⌘R`** to install and run on first connection).

##### Option B: Command-line `xcodebuild` + `devicectl`
```bash
# List connected devices and their identifiers (UDID)
xcrun devicectl list devices

# Build the Debug app for devices
xcodebuild \
  -project app/MobileCode.xcodeproj \
  -scheme MobileCode \
  -configuration Debug \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/dd \
  -allowProvisioningUpdates \
  build

# Install to the device
xcrun devicectl device install app \
  --device <DEVICE_UDID> \
  build/dd/Build/Products/Debug-iphoneos/MobileCode.app
```

##### Option C: Sideload (SideStore / AltStore / LiveContainer)
Package the generated `MobileCode.app` as `Payload/MobileCode.app` → zip it into `MobileCode.ipa`, then sign and install it with SideStore / AltStore or import it into LiveContainer (keep `get-task-allow` enabled so StikDebug can activate JIT).

#### 2.2.6 Step 5 (optional): Build an offline `dsh` bundle

A prebuilt bundle is attached to every [release](https://github.com/lawrence1918/MobileCode/releases/latest). To build it yourself (macOS or Linux, no Docker needed):

```bash
./scripts/build-dsh-bundle.sh
# Output: dist/dsh-bundle/dsh-linux-arm64-<version>.tar.gz
```

---

## 3. Getting Started

### 3.1 Launch the app and activate JIT

Running QEMU TCG at full speed on iOS requires JIT for the process (`CS_DEBUGGED` + iOS 26+ TXM RX page authorization). Three launch methods are supported:

#### Method 1: Launch on the device without a computer (recommended: LocalDevVPN + StikDebug)
1. Install **LocalDevVPN** and **StikDebug** on your iPhone / iPad (and make sure the **UTM script** supporting the `brk #0x69` handshake is imported/enabled in StikDebug).
2. Open **LocalDevVPN** and connect the local loopback VPN.
3. Open **MobileCode**; it checks `CS_DEBUGGED` on launch:
   - If JIT isn't active yet, the launch screen shows a prompt with a button → tap it to jump to **StikDebug** and attach to the MobileCode process.
   - Once activated, switch back to **MobileCode**; the app pre-allocates the TXM RX region and boots the Debian ARM64 VM into the workbench within **2–5 seconds**.

#### Method 2: One-command JIT launch from a connected Mac (recommended for development)
No StikDebug needed — the iOS 26+ `brk #0x69` JIT handshake is done through `devicectl` + `lldb` on the Mac:

```bash
./scripts/run-device-jit.sh <DEVICE_UDID> brk <YOUR_BUNDLE_ID>
# Example:
# ./scripts/run-device-jit.sh FE0CA3BF-F37A-5B67-94CA-471CA42F9ADD brk com.gcr8f42zh4.mobilecode
```

#### Method 3: Skip the VM (Native API mode)
If JIT isn't convenient on the current device, tap **Native API Only** on the launch screen to skip the VM, then enter any OpenAI-compatible or Anthropic API key under **Settings → Native API** to start coding conversations right away.

---

### 3.2 First-run checklist

1. **Language and skin**:
   - Tap the gear at the bottom left of the sidebar → **Settings → Appearance & Language**.
   - **Language** switches live between `Follow system / Simplified Chinese / English`, no restart needed.
   - Under **Skin**, pick a built-in theme or import/export opencode theme JSON and custom wallpapers.

2. **Install and sign in to agent CLIs**:
   - Go to **Settings → Agent Harness**.
   - Install **Claude Code (`claude`)**, **Codex (`codex`)**, **Antigravity (`agy`)**, **OpenCode (`opencode`)** or **DSH (`dsh`)** as needed (you can also tap **Import archive** to install a `.tar.gz` offline).
   - All CLIs are installed on the separate `/data` disk and survive base-image upgrades or system-layer resets.
   - After installing, choose a sign-in method:
     - **Browser OAuth**: launches the system `ASWebAuthenticationSession`; the callback is passed through to the VM automatically.
     - **Paste an authorization code / API key**: API keys are stored securely in the iOS Keychain and injected only when the corresponding CLI starts.

3. **Enable the screen-off keep-alive fallback (strongly recommended)**:
   - Go to **Settings → Screen-off & Background**.
   - The silent-audio primary channel starts automatically with the VM; grant **"Always" low-power location access** so the VM keeps running while the screen is locked, during phone calls, video playback or other audio apps.

4. **Data disk and concurrency (optional)**:
   - **Data disk (`/data`)**: a 16 GB sparse disk by default (uses only what's written); expand online to **32 GB / 64 GB** in Settings, or tap **Clear caches & reclaim space** to empty the `npm / pip / uv` caches and run `fstrim`.
   - **Max active CLIs**: `4` by default, adjustable `1–8`; above `8` it enters **Unrestricted** mode.

---

### 3.3 Everyday use

1. **Prepare a repository**:
   - When creating a session, tap **New repository** to initialize a Git repo under `Workspaces/`;
   - or open the iOS **Files app → On My iPhone / iPad → MobileCode → Workspaces** and copy or clone an existing project there.
2. **Create and run a session**:
   - Tap **New session (`+`)** → choose the repository, agent engine, model / reasoning effort, initial permission level, and whether to use a **dedicated Git worktree** (creates branch `mobilecode/<session>` so parallel tasks don't overwrite each other).
3. **Tips for chatting and control**:
   - **Live permission switching**: the button at the bottom left of the input switches between `Approval` / `Auto edits` / `Auto` / `Full access`, effective from the next tool call.
   - **Send queue**: send your next prompt while the agent is thinking or running tools and it goes into the **pending queue** above the input; each message supports **⚡ Send now** (interrupt the current turn), **✏️ Edit** or **↩️ Withdraw**.
   - **Two-stage stop**: the stop button first sends a gentle interrupt (`session/cancel`); if the CLI doesn't respond, tap again to kill its whole `/proc` process tree.
   - **Cross-engine handoff**: when one provider runs out of quota or you want another model to review, type `/handoff` or tap Handoff in the top bar to switch to another agent while keeping the current worktree and recent context.
   - **Slash commands**: type `/` in the input to open the command palette:
     - `/new` — create a new session
     - `/permissions` — adjust the session's permission mode, model and reasoning effort
     - `/handoff` — hand the session to another agent provider
     - `/diff` — view the native diff of the current worktree
     - `/terminal` — open the guest interactive terminal
     - `/preview` — open the local web preview of a detected dev server
     - `/theme` — switch or customize skins
     - `/settings` / `/sessions` — open settings or the session sidebar

---

### 3.4 Troubleshooting

- **JIT required / VM doesn't start after returning from StikDebug**:
  - Make sure **LocalDevVPN** is connected and StikDebug has the UTM script supporting `brk #0x69` enabled; make sure the app is Debug-signed (with `get-task-allow`).
- **Tasks stop after a long time with the screen off**:
  - Check that the audio channel shows as running under **Settings → Screen-off & Background**, and set the system location permission to **Always** (not *While Using the App*).
- **Out of disk space in the container or broken system packages**:
  - First tap **Clear caches & reclaim space** under **Settings → Data disk**, or expand it online to 32 / 64 GB;
  - To reset the system environment, tap **Reset system layer only** (installed CLIs, logins and `Workspaces` code in `/data` are kept).
- **Viewing logs**:
  - Diagnostic logs live in the app container under `Library/Application Support/vm/` (`harness.log`, `console.log`, `qemu.log`). Pull them from a connected device with:
    ```bash
    xcrun devicectl device copy from --device <DEVICE_UDID> \
      --domain-type appDataContainer --domain-identifier <YOUR_BUNDLE_ID> \
      --source "Library/Application Support/vm/harness.log" --destination ./harness.log
    ```

---

## 4. Tests and Further Reading

### Run the host unit tests
```bash
cd host && swift test
```

### Further documentation (in Chinese)
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — layered architecture, dynamic memory calculation and three-tier storage
- [docs/PROTOCOL_SPEC.md](docs/PROTOCOL_SPEC.md) — Virtio-Serial / ACP communication and approval protocol
- [docs/FRONTEND_API.md](docs/FRONTEND_API.md) — SwiftUI frontend and the `MobileCodeEngine` facade
- [docs/BUILD_AND_DEPLOYMENT.md](docs/BUILD_AND_DEPLOYMENT.md) — cross-compilation, kernel and signing
- [docs/PROGRESS.md](docs/PROGRESS.md) — development history, on-device verification notes and known issues
