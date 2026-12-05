import Foundation

/// How a harness can be signed in. Every method is completed by the user: OAuth pages open in the
/// system authentication browser, codes and API keys are typed by the user.
public enum HarnessLoginMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case claudeSubscription      // claude auth login --claudeai
    case claudeConsole           // claude auth login --console
    case codexBrowser            // codex login (callback to the guest's 127.0.0.1:1455)
    case codexDeviceCode         // codex login --device-auth
    case googleAccount           // agy (first launch signs in with Google)
    case openCodeInteractive     // opencode auth login

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .claudeSubscription: return "Claude 订阅账号（Pro / Max）"
        case .claudeConsole: return "Anthropic Console（API 计费）"
        case .codexBrowser: return "ChatGPT 账号 · 浏览器登录"
        case .codexDeviceCode: return "ChatGPT 账号 · 设备码"
        case .googleAccount: return "Google 账号"
        case .openCodeInteractive: return "选择提供商（交互式）"
        }
    }

    public var hint: String {
        switch self {
        case .claudeSubscription, .claudeConsole:
            return "在登录页完成授权后，复制页面显示的授权码，粘贴到下方输入框。"
        case .codexBrowser:
            return "登录页回调会经端口转发送回虚拟机内的 codex，完成后自动检测。"
        case .codexDeviceCode:
            return "打开链接并输入终端显示的一次性代码（需在 ChatGPT 安全设置中允许设备码登录）。"
        case .googleAccount:
            return "agy 首次启动会请求 Google 登录；若终端出现选项，用方向键和回车选择。"
        case .openCodeInteractive:
            return "在终端里用方向键选择提供商，按提示粘贴密钥或打开登录页。"
        }
    }
}

/// API-key sign-in: the key lives in the iOS Keychain and is either injected as `envVar` when the
/// harness starts, or handed once to `applyScript` (via `$MC_API_KEY`, never on a command line).
public struct HarnessAPIKeySpec: Sendable {
    public let envVar: String
    public let label: String
    public let placeholder: String
    public let injectIntoEnvironment: Bool
    public let applyScript: String?
}

/// Everything MobileCode needs to install, check, sign in and launch one guest CLI.
public struct HarnessSpec: Sendable, Identifiable {
    public let kind: AgentProviderKind
    public let binary: String
    public let vendor: String
    public let summary: String
    /// npm package (global install under /usr/lib/node_modules), nil for non-npm installs.
    public let npmPackage: String?
    public let installScript: String
    /// Optional offline archive installer script (reads archive path from `MC_ARCHIVE_PATH`).
    public let archiveInstallScript: String?
    public let uninstallScript: String
    /// Prints the installed version on stdout; exit status non-zero when not installed.
    public let versionScript: String
    /// Exit status 0 when signed in; stdout is a one-line description.
    public let authStatusScript: String?
    public let logoutScript: String?
    public let loginMethods: [HarnessLoginMethod]
    public let apiKey: HarnessAPIKeySpec?
    public let installNote: String

    public init(
        kind: AgentProviderKind,
        binary: String,
        vendor: String,
        summary: String,
        npmPackage: String?,
        installScript: String,
        archiveInstallScript: String? = nil,
        uninstallScript: String,
        versionScript: String,
        authStatusScript: String?,
        logoutScript: String?,
        loginMethods: [HarnessLoginMethod],
        apiKey: HarnessAPIKeySpec?,
        installNote: String
    ) {
        self.kind = kind
        self.binary = binary
        self.vendor = vendor
        self.summary = summary
        self.npmPackage = npmPackage
        self.installScript = installScript
        self.archiveInstallScript = archiveInstallScript
        self.uninstallScript = uninstallScript
        self.versionScript = versionScript
        self.authStatusScript = authStatusScript
        self.logoutScript = logoutScript
        self.loginMethods = loginMethods
        self.apiKey = apiKey
        self.installNote = installNote
    }

    public var id: AgentProviderKind { kind }

    public func loginArgv(_ method: HarnessLoginMethod) -> [String] {
        switch method {
        case .claudeSubscription: return ["claude", "auth", "login", "--claudeai"]
        case .claudeConsole: return ["claude", "auth", "login", "--console"]
        case .codexBrowser: return ["codex", "login"]
        case .codexDeviceCode: return ["codex", "login", "--device-auth"]
        case .googleAccount: return ["agy"]
        case .openCodeInteractive: return ["opencode", "auth", "login"]
        }
    }
}

public enum HarnessCatalog {
    /// Harnesses shown in Settings → Harness, in display order.
    public static let all: [HarnessSpec] = [claude, codex, antigravity, deepSeek, openCode]

    public static func spec(for kind: AgentProviderKind) -> HarnessSpec? {
        all.first { $0.kind == kind }
    }

    /// Shared prologue for install/uninstall scripts run through `bash -lc` in a guest PTY.
    static let prologue = """
    set -eo pipefail
    export HOME=/root PATH=/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    export npm_config_update_notifier=false npm_config_fund=false npm_config_audit=false
    # Guest /tmp is a 64 MB tmpfs; keep mktemp/npm/installer temp files on the ext4 root disk.
    mkdir -p "$HOME/.cache/mc-tmp"
    export TMPDIR="$HOME/.cache/mc-tmp"
    mc_step() { printf '\\n\\033[1;36m==> %s\\033[0m\\n' "$*"; }
    mc_rm() {
      for p in "$@"; do
        [ -e "$p" ] || [ -L "$p" ] || continue
        rm -rf "$p" 2>/dev/null || mv -f "$p" "${p}.corrupt.$$" 2>/dev/null || true
      done
    }
    mc_net() {
      mc_step "检查网络: $1"
      curl -fsS -m 25 -o /dev/null "$1" || { echo "无法访问 $1 —— 请确认设备联网（虚拟机经 Slirp NAT 上网）"; exit 3; }
    }
    """

    static func npmVersionScript(_ pkg: String, binary: String) -> String {
        """
        command -v \(binary) >/dev/null 2>&1 || exit 1
        f=/usr/lib/node_modules/\(pkg)/package.json
        [ -f "$f" ] && sed -n 's/^ *"version": *"\\([^"]*\\)".*/\\1/p' "$f" | head -1 || echo installed
        """
    }

    static func npmInstall(_ pkg: String, binary: String, extra: String = "") -> String {
        """
        \(prologue)
        mc_net https://registry.npmjs.org/
        \(extra)
        mc_step "npm install -g \(pkg)（TCG 模拟下可能需要数分钟）"
        npm install -g --no-audit --no-fund \(pkg)@latest
        sync 2>/dev/null || true
        mc_step "完成: $(command -v \(binary))"
        """
    }

    static func npmUninstall(_ pkg: String) -> String {
        """
        \(prologue)
        mc_step "npm uninstall -g \(pkg)"
        npm uninstall -g \(pkg)
        sync 2>/dev/null || true
        """
    }

    public static let claude = HarnessSpec(
        kind: .claudeCode,
        binary: "claude",
        vendor: "Anthropic",
        summary: "Claude Code 官方 CLI",
        npmPackage: "@anthropic-ai/claude-code",
        installScript: npmInstall("@anthropic-ai/claude-code", binary: "claude"),
        uninstallScript: npmUninstall("@anthropic-ai/claude-code"),
        versionScript: npmVersionScript("@anthropic-ai/claude-code", binary: "claude"),
        authStatusScript: """
        out=$(claude auth status --text 2>&1); rc=$?
        printf '%s\\n' "$out" | grep -v '^\\s*$' | head -2 | tr '\\n' ' '
        exit $rc
        """,
        logoutScript: "claude auth logout",
        loginMethods: [.claudeSubscription, .claudeConsole],
        apiKey: HarnessAPIKeySpec(envVar: "ANTHROPIC_API_KEY", label: "Anthropic API Key",
                                  placeholder: "sk-ant-…", injectIntoEnvironment: true, applyScript: nil),
        installNote: "npm 全局安装 @anthropic-ai/claude-code"
    )

    public static let codex = HarnessSpec(
        kind: .codex,
        binary: "codex",
        vendor: "OpenAI",
        summary: "Codex CLI",
        npmPackage: "@openai/codex",
        installScript: npmInstall("@openai/codex", binary: "codex"),
        uninstallScript: npmUninstall("@openai/codex"),
        versionScript: npmVersionScript("@openai/codex", binary: "codex"),
        authStatusScript: """
        out=$(codex login status 2>&1); rc=$?
        printf '%s\\n' "$out" | tail -1
        exit $rc
        """,
        logoutScript: "codex logout",
        loginMethods: [.codexBrowser, .codexDeviceCode],
        apiKey: HarnessAPIKeySpec(envVar: "OPENAI_API_KEY", label: "OpenAI API Key", placeholder: "sk-…",
                                  injectIntoEnvironment: false,
                                  applyScript: "printenv MC_API_KEY | codex login --with-api-key"),
        installNote: "npm 全局安装 @openai/codex"
    )

    public static let antigravity = HarnessSpec(
        kind: .antigravity,
        binary: "agy",
        vendor: "Google",
        summary: "Antigravity CLI（agy）",
        npmPackage: nil,
        installScript: """
        \(prologue)
        mc_net https://antigravity.google/cli/install.sh
        mc_step "下载 Antigravity CLI 安装脚本"
        tmp=$(mktemp -d)
        bin="$HOME/.local/bin/agy"
        bak=""
        restore_and_clean() {
          if [ -n "$bak" ] && [ -e "$bak" ]; then
            if [ -x "$bak" ] && [ ! -x "$bin" ]; then
              rm -rf "$bin" 2>/dev/null || true
              mv -f "$bak" "$bin" 2>/dev/null || true
            else
              rm -rf "$bak" 2>/dev/null || true
            fi
          fi
          rm -rf "$tmp" 2>/dev/null || true
        }
        trap restore_and_clean EXIT
        curl -fsSL https://antigravity.google/cli/install.sh -o "$tmp/install.sh"
        # 官方 install.sh 若检测到 ~/.local/bin/agy 已存在会直接 exit 0 跳过安装（即使旧文件已损坏或无执行权限）。
        # 在同目录重命名（同文件系统原子 rename，不经过 64 MB /tmp tmpfs，避免跨盘拷贝触发 ENOSPC）。
        if [ -e "$bin" ] || [ -L "$bin" ]; then
          mc_step "移走旧的 $bin 以执行全新安装"
          bak="$HOME/.local/bin/.agy.bak.$$"
          mv -f "$bin" "$bak"
        fi
        mc_step "运行安装脚本（安装到 ~/.local/bin/agy）"
        AGY_CLI_DISABLE_AUTO_UPDATE=true bash "$tmp/install.sh"
        [ -f "$bin" ] || { echo "未找到 $bin，安装失败"; exit 4; }
        chmod 755 "$bin"
        mc_step "验证 agy 可执行性"
        ver=$(AGY_CLI_DISABLE_AUTO_UPDATE=true timeout 60 "$bin" --version 2>&1) || {
          echo "agy 安装后无法运行: $ver"
          exit 42
        }
        if [ -n "$bak" ]; then rm -rf "$bak" 2>/dev/null || true; bak=""; fi
        sync 2>/dev/null || true
        mc_step "完成: $bin ($ver)"
        """,
        uninstallScript: """
        \(prologue)
        mc_step "删除 ~/.local/bin/agy"
        rm -rf "$HOME/.local/bin/agy" "$HOME/.local/bin"/.agy.bak.* "$HOME/.cache/antigravity/staging" 2>/dev/null || true
        sync 2>/dev/null || true
        """,
        versionScript: """
        bin=$(command -v agy 2>/dev/null || true)
        if [ -z "$bin" ] && [ -e "$HOME/.local/bin/agy" ]; then
          bin="$HOME/.local/bin/agy"
        fi
        [ -n "$bin" ] || exit 1
        if [ -f "$bin" ] && [ ! -x "$bin" ]; then
          chmod 755 "$bin" 2>/dev/null || true
        fi
        out=$(AGY_CLI_DISABLE_AUTO_UPDATE=true timeout 60 "$bin" --version 2>&1); rc=$?
        line=$(printf '%s\\n' "$out" | grep -v '^[[:space:]]*$' | head -1)
        if [ "$rc" -ne 0 ] && [ -z "$line" ]; then
          echo "agy 无法执行（exit $rc），可能已损坏，请重新安装"
          exit 42
        fi
        if [ "$rc" -eq 126 ] || [ "$rc" -eq 127 ]; then
          printf '%s\\n' "${line:-agy 无法执行（exit $rc），请重新安装}"
          exit 42
        fi
        printf '%s\\n' "${line:-installed}"
        """,
        authStatusScript: """
        f=$(find "$HOME/.gemini" -maxdepth 3 -type f \\( -iname '*oauth*' -o -iname '*token*' -o -iname '*credential*' -o -iname 'google_accounts.json' \\) 2>/dev/null | head -1)
        [ -n "$f" ] || { echo "未登录"; exit 1; }
        echo "已登录（$(basename "$f")）"
        """,
        logoutScript: """
        find "$HOME/.gemini" -maxdepth 3 -type f \\( -iname '*oauth*' -o -iname '*token*' -o -iname '*credential*' -o -iname 'google_accounts.json' \\) -delete 2>/dev/null; true
        """,
        loginMethods: [.googleAccount],
        apiKey: nil,
        installNote: "官方脚本 antigravity.google/cli/install.sh，安装到 ~/.local/bin"
    )

    public static let deepSeek = HarnessSpec(
        kind: .deepSeekHarness,
        binary: "dsh",
        vendor: "DeepSeek",
        summary: "DeepSeek Harness（ACP / dsh web）",
        npmPackage: "@deepseek-ai/dsh",
        installScript: """
        \(prologue)
        mc_net https://nodejs.org/dist/
        mc_net https://registry.npmjs.org/
        NODE_VER="v24.23.0"
        NODE_SHA256="bf65da170e4379961830989f2ae8e56cc537797ff836568da955ea66a267a7fd"
        BIN_LINK="$HOME/.local/bin/dsh"
        rm -rf "$HOME/.cache/mc-tmp"/tmp.* 2>/dev/null || true
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp" 2>/dev/null || true' EXIT

        mc_step "清理旧缓存与残留的全局 dsh（免 build-essential 编译）"
        mc_rm "$HOME/.npm" /usr/lib/node_modules/@deepseek-ai/dsh /usr/local/lib/node_modules/@deepseek-ai/dsh /usr/local/bin/dsh /usr/bin/dsh
        mkdir -p "$HOME/.npm" 2>/dev/null || true
        apt-get clean 2>/dev/null || true
        avail_mb=$(df -Pm / | awk 'NR==2 {print $4}')
        echo "当前虚拟磁盘可用空间: ${avail_mb:-unknown} MB"
        if [ -n "$avail_mb" ] && [ "$avail_mb" -lt 1100 ]; then
          echo "警告: 虚拟磁盘剩余空间较少（${avail_mb} MB），若安装失败请先卸载不用的 CLI 释放空间"
        fi

        NODE_DIR=""
        for cand in "$HOME/.local/dsh-node" "$HOME/.local/dsh-node2" "/opt/dsh-node"; do
          if [ -x "$cand/bin/node" ] && [ "$("$cand/bin/node" -v 2>/dev/null)" = "$NODE_VER" ] && PATH="$cand/bin:$PATH" "$cand/bin/node" "$cand/lib/node_modules/npm/bin/npm-cli.js" --version >/dev/null 2>&1; then
            NODE_DIR="$cand"
            break
          fi
        done
        if [ -n "$NODE_DIR" ]; then
          mc_step "已就绪预编译 Node $NODE_VER: $NODE_DIR（跳过下载）"
        else
          for cand in "$HOME/.local/dsh-node" "$HOME/.local/dsh-node2" "/opt/dsh-node"; do
            mc_rm "$cand"
            if mkdir -p "$cand" 2>/dev/null && touch "$cand/.mc-probe" 2>/dev/null; then
              rm -f "$cand/.mc-probe"
              NODE_DIR="$cand"
              break
            fi
          done
          [ -n "$NODE_DIR" ] || { echo "无法创建 Node 24 安装目录"; exit 5; }
          mc_step "下载官方预编译 Node $NODE_VER (linux-arm64) -> $NODE_DIR"
          url="https://nodejs.org/dist/${NODE_VER}/node-${NODE_VER}-linux-arm64.tar.gz"
          curl -fL --progress-bar "$url" -o "$tmp/node.tar.gz"
          echo "${NODE_SHA256}  $tmp/node.tar.gz" | sha256sum -c -
          tar -xzf "$tmp/node.tar.gz" --strip-components=1 --exclude='*/include' --exclude='*/share' -C "$NODE_DIR"
          rm -f "$tmp/node.tar.gz"
          sync 2>/dev/null || true
        fi

        APP_DIR=""
        for cand in "$HOME/.local/dsh-app" "$HOME/.local/dsh-pkg" "/opt/dsh-app"; do
          if [ -f "$cand/node_modules/@deepseek-ai/dsh/package.json" ] && touch "$cand/.mc-probe" 2>/dev/null; then
            rm -f "$cand/.mc-probe"
            APP_DIR="$cand"
            break
          fi
        done
        if [ -z "$APP_DIR" ]; then
          for cand in "$HOME/.local/dsh-app" "$HOME/.local/dsh-pkg" "/opt/dsh-app"; do
            mc_rm "$cand"
            if mkdir -p "$cand" 2>/dev/null && touch "$cand/.mc-probe" 2>/dev/null; then
              rm -f "$cand/.mc-probe"
              APP_DIR="$cand"
              break
            fi
          done
        fi
        [ -n "$APP_DIR" ] || { echo "无法创建 dsh 安装目录"; exit 5; }

        mc_step "安装 @deepseek-ai/dsh -> $APP_DIR（纯预编译 linux-arm64，--ignore-scripts 跳过 C++ 编译）"
        [ -f "$APP_DIR/package.json" ] || printf '{"name":"mobilecode-dsh","private":true}\\n' > "$APP_DIR/package.json"
        (
          cd "$APP_DIR"
          guest_mem_mb=$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 512)
          heap_mb=$(( guest_mem_mb * 60 / 100 ))
          [ "$heap_mb" -lt 384 ] && heap_mb=384
          [ "$heap_mb" -gt 1536 ] && heap_mb=1536
          PATH="$NODE_DIR/bin:$PATH" NODE_OPTIONS="--max-old-space-size=${heap_mb}" "$NODE_DIR/bin/node" "$NODE_DIR/lib/node_modules/npm/bin/npm-cli.js" install --ignore-scripts --omit=dev --no-audit --no-fund --prefer-online --maxsockets=6 --cache "$tmp/npm-cache" @deepseek-ai/dsh@latest
        )
        rm -rf "$tmp/npm-cache"

        mc_step "清理非 Linux ARM64 预编译文件并写入 dsh 启动器"
        rm -rf "$APP_DIR/node_modules/node-pty/prebuilds/darwin-arm64" "$APP_DIR/node_modules/node-pty/prebuilds/darwin-x64" "$APP_DIR/node_modules/node-pty/prebuilds/linux-x64" "$APP_DIR/node_modules/node-pty/prebuilds/win32-arm64" "$APP_DIR/node_modules/node-pty/prebuilds/win32-x64" "$APP_DIR/node_modules/@deepseek-ai/libreoffice-kit/frame-forwarding/prebuilds" 2>/dev/null || true
        find "$APP_DIR/node_modules" -type f -name '*.map' -delete 2>/dev/null || true
        find "$APP_DIR/node_modules/node-pty/prebuilds" -type f -name 'spawn-helper' -exec chmod 755 {} + 2>/dev/null || true

        mkdir -p "$HOME/.local/bin"
        cat > "$BIN_LINK" <<EOF
        #!/bin/sh
        export PATH="${NODE_DIR}/bin:\\$PATH"
        exec "${NODE_DIR}/bin/node" "${APP_DIR}/node_modules/@deepseek-ai/dsh/lib/bin.js" "\\$@"
        EOF
        chmod 755 "$BIN_LINK"

        mc_step "验证 dsh 可执行性"
        ver=$("$BIN_LINK" --version 2>&1) || { echo "dsh 验证失败: $ver"; exit 42; }
        sync 2>/dev/null || true
        mc_step "完成: $BIN_LINK ($ver)"
        """,
        archiveInstallScript: """
        \(prologue)
        [ -n "${MC_ARCHIVE_PATH:-}" ] || { echo "未指定压缩包路径（MC_ARCHIVE_PATH 为空）"; exit 2; }
        [ -f "$MC_ARCHIVE_PATH" ] || { echo "找不到导入的压缩包: $MC_ARCHIVE_PATH"; exit 2; }
        BIN_LINK="$HOME/.local/bin/dsh"
        rm -rf "$HOME/.cache/mc-tmp"/tmp.* 2>/dev/null || true

        mc_step "准备从本地预编译压缩包安装 dsh（零编译、低内存）"
        ls -lh "$MC_ARCHIVE_PATH"
        mc_rm "$HOME/.npm" /usr/lib/node_modules/@deepseek-ai/dsh /usr/local/lib/node_modules/@deepseek-ai/dsh /usr/local/bin/dsh /usr/bin/dsh \
          "$HOME/.local/dsh-app" "$HOME/.local/dsh-pkg" "/opt/dsh-app" "$HOME/.local/dsh-node" "$HOME/.local/dsh-node2" "/opt/dsh-node"
        apt-get clean 2>/dev/null || true
        avail_mb=$(df -Pm / | awk 'NR==2 {print $4}')
        echo "当前虚拟磁盘可用空间: ${avail_mb:-unknown} MB"

        BUNDLE_DIR=""
        for cand in "$HOME/.local/dsh-bundle" "$HOME/.local/dsh-bundle2" "/opt/dsh-bundle"; do
          mc_rm "$cand"
          if mkdir -p "$cand" 2>/dev/null && touch "$cand/.mc-probe" 2>/dev/null; then
            rm -f "$cand/.mc-probe"
            BUNDLE_DIR="$cand"
            break
          fi
        done
        [ -n "$BUNDLE_DIR" ] || { echo "无法创建 dsh 解压目录"; exit 5; }

        mc_step "解压预编译包 -> $BUNDLE_DIR"
        tar -xzf "$MC_ARCHIVE_PATH" -C "$BUNDLE_DIR"

        # 兼容压缩包自带一层顶级目录的情况
        ROOT_DIR="$BUNDLE_DIR"
        if [ ! -f "$ROOT_DIR/app/node_modules/@deepseek-ai/dsh/lib/bin.js" ]; then
          found=$(find "$BUNDLE_DIR" -maxdepth 4 -path '*/node_modules/@deepseek-ai/dsh/lib/bin.js' 2>/dev/null | head -1)
          if [ -n "$found" ]; then
            APP_SUB="${found%/node_modules/@deepseek-ai/dsh/lib/bin.js}"
            ROOT_DIR="$(dirname "$APP_SUB")"
          fi
        fi

        NODE_BIN="$ROOT_DIR/node/bin/node"
        DSH_ENTRY="$ROOT_DIR/app/node_modules/@deepseek-ai/dsh/lib/bin.js"
        [ -f "$DSH_ENTRY" ] || { echo "压缩包结构无效：未找到 app/node_modules/@deepseek-ai/dsh/lib/bin.js（请使用 scripts/build-dsh-bundle.sh 生成的包）"; exit 4; }
        [ -f "$NODE_BIN" ] || { echo "压缩包结构无效：未找到内置 node/bin/node"; exit 4; }
        chmod 755 "$NODE_BIN"
        [ -f "$ROOT_DIR/bin/dsh" ] && chmod 755 "$ROOT_DIR/bin/dsh" || true
        find "$ROOT_DIR/app/node_modules/node-pty/prebuilds" -type f -name 'spawn-helper' -exec chmod 755 {} + 2>/dev/null || true

        mkdir -p "$HOME/.local/bin"
        cat > "$BIN_LINK" <<EOF
        #!/bin/sh
        export PATH="${ROOT_DIR}/node/bin:\\$PATH"
        exec "${NODE_BIN}" "${DSH_ENTRY}" "\\$@"
        EOF
        chmod 755 "$BIN_LINK"

        mc_step "验证 dsh 可执行性"
        ver=$("$BIN_LINK" --version 2>&1) || { echo "dsh 验证失败: $ver"; exit 42; }
        sync 2>/dev/null || true
        mc_step "完成: $BIN_LINK ($ver)"
        """,
        uninstallScript: """
        \(prologue)
        mc_step "清理 dsh 及其独立 Node 24 运行时"
        mc_rm "$HOME/.local/bin/dsh" "$HOME/.local/dsh-bundle" "$HOME/.local/dsh-bundle2" "/opt/dsh-bundle" \
          "$HOME/.local/dsh-app" "$HOME/.local/dsh-pkg" "/opt/dsh-app" "$HOME/.local/dsh-node" "$HOME/.local/dsh-node2" "/opt/dsh-node"
        npm uninstall -g @deepseek-ai/dsh 2>/dev/null || true
        mc_rm /usr/lib/node_modules/@deepseek-ai/dsh /usr/local/lib/node_modules/@deepseek-ai/dsh
        sync 2>/dev/null || true
        """,
        versionScript: """
        command -v dsh >/dev/null 2>&1 || exit 1
        for d in "$HOME/.local/dsh-bundle/app" "$HOME/.local/dsh-bundle2/app" "/opt/dsh-bundle/app" "$HOME/.local/dsh-app" "$HOME/.local/dsh-pkg" "/opt/dsh-app"; do
          app_pkg="$d/node_modules/@deepseek-ai/dsh/package.json"
          if [ -f "$app_pkg" ]; then
            sed -n 's/^ *"version": *"\\([^"]*\\)".*/\\1/p' "$app_pkg" | head -1
            exit 0
          fi
        done
        f=/usr/lib/node_modules/@deepseek-ai/dsh/package.json
        [ -f "$f" ] && sed -n 's/^ *"version": *"\\([^"]*\\)".*/\\1/p' "$f" | head -1 || echo installed
        """,
        authStatusScript: """
        if [ -n "$DEEPSEEK_API_KEY" ]; then echo "API Key（钥匙串）"; exit 0; fi
        grep -qs -E 'DEEPSEEK_API_KEY|MOBILECODE_DSH_RELAY' "$HOME/.dsh/.credentials.yaml" && { echo "API Key（~/.dsh）"; exit 0; }
        echo "未配置 API Key"; exit 1
        """,
        logoutScript: nil,
        loginMethods: [],
        apiKey: HarnessAPIKeySpec(envVar: "DEEPSEEK_API_KEY", label: "DeepSeek API Key", placeholder: "sk-…",
                                  injectIntoEnvironment: true, applyScript: nil),
        installNote: "推荐点「从文件导入压缩包」导入预编译 dsh-linux-arm64-*.tar.gz（低内存、约 30 秒）；小内存设备在线安装仍可能 OOM"
    )

    public static let openCode = HarnessSpec(
        kind: .openCode,
        binary: "opencode",
        vendor: "SST",
        summary: "OpenCode 多提供商 CLI",
        npmPackage: "opencode-ai",
        installScript: npmInstall("opencode-ai", binary: "opencode"),
        uninstallScript: npmUninstall("opencode-ai"),
        versionScript: npmVersionScript("opencode-ai", binary: "opencode"),
        authStatusScript: """
        f="$HOME/.local/share/opencode/auth.json"
        [ -s "$f" ] && grep -q '"type"' "$f" && { echo "已配置凭据"; exit 0; }
        echo "未登录"; exit 1
        """,
        logoutScript: "rm -f \"$HOME/.local/share/opencode/auth.json\"",
        loginMethods: [.openCodeInteractive],
        apiKey: nil,
        installNote: "npm 全局安装 opencode-ai"
    )
}
