import SwiftUI
import UIKit
import UniformTypeIdentifiers
import MobileCodeCore

// MARK: - List

/// Settings → Agent Harness: install state and sign-in state of every guest CLI.
struct HarnessListView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        Form {
            Section {
                ForEach(HarnessCatalog.all) { spec in
                    NavigationLink { HarnessDetailView(kind: spec.kind) } label: {
                        HarnessRowLabel(spec: spec, status: model.harness(spec.kind))
                    }
                    .themedRow(theme)
                }
            } footer: {
                Text(theme.tr(
                    "CLI 安装在独立数据盘 (/data) 中，重置系统层或升级基础镜像后依然保留。每个 CLI 均可选择官方登录或直连中转站（仅修改配置文件，不启动代理）。",
                    "CLIs are installed on the dedicated /data disk and survive system-layer resets or base image updates. Each CLI supports official sign-in or a direct relay endpoint (config-file only, no local proxy)."
                ))
            }
            if model.isDemo {
                Section { Text(theme.tr("演示模式：没有运行中的虚拟机，安装与登录不可用。", "Demo mode: no guest VM running; install and sign-in are unavailable.")).foregroundStyle(theme.warning).themedRow(theme) }
            }
        }
        .themedForm(theme)
        .navigationTitle("Agent Harness")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { model.refreshHarnesses() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(model.isDemo)
            }
        }
    }
}

struct HarnessRowLabel: View {
    @Environment(\.theme) private var theme
    let spec: HarnessSpec
    let status: HarnessStatus

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: spec.kind.symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(spec.kind.tint(theme))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(spec.binary).font(theme.mono(0.92, weight: .semibold))
                    Text(spec.vendor).font(theme.mono(0.72)).foregroundStyle(theme.muted)
                }
                HStack(spacing: 8) {
                    InstallBadge(install: status.install)
                    if status.isRelayActive {
                        Text("· " + theme.tr("中转站", "Relay"))
                            .font(theme.mono(0.72))
                            .foregroundStyle(theme.success)
                            .lineLimit(1)
                    } else if status.install.isInstalled || status.hasStoredAPIKey {
                        AuthBadge(auth: status.auth)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }
}

struct InstallBadge: View {
    @Environment(\.theme) private var theme
    let install: HarnessStatus.Install

    var body: some View {
        let (text, color): (String, Color) = switch install {
        case .unknown: (theme.tr("未检测", "Unknown"), theme.muted)
        case .checking: (theme.tr("检测中…", "Checking…"), theme.muted)
        case .notInstalled: (theme.tr("未安装", "Not Installed"), theme.warning)
        case .installing: (theme.tr("安装中…", "Installing…"), theme.info)
        case .uninstalling: (theme.tr("卸载中…", "Uninstalling…"), theme.info)
        case .installed(let v): ("v\(v)", theme.success)
        case .failed: (theme.tr("安装失败", "Failed"), theme.error)
        }
        Text(text).font(theme.mono(0.72)).foregroundStyle(color).lineLimit(1)
    }
}

struct AuthBadge: View {
    @Environment(\.theme) private var theme
    let auth: HarnessStatus.Auth

    var body: some View {
        let (text, color): (String, Color) = switch auth {
        case .unknown: (theme.tr("登录状态未知", "Auth Unknown"), theme.muted)
        case .checking: (theme.tr("检查登录…", "Checking…"), theme.muted)
        case .loggedOut: (theme.tr("未登录", "Signed Out"), theme.warning)
        case .loggedIn: (theme.tr("已登录", "Signed In"), theme.success)
        }
        Text("· " + text).font(theme.mono(0.72)).foregroundStyle(color).lineLimit(1)
    }
}

// MARK: - Detail

struct HarnessDetailView: View {
    private enum ConnectionTab: String, CaseIterable, Identifiable {
        case login
        case relay
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let kind: AgentProviderKind

    @State private var connectionTab: ConnectionTab = .login
    @State private var didInitTab = false
    @State private var apiKey = ""
    @State private var code = ""
    @State private var confirmUninstall = false
    @State private var showArchiveImporter = false

    // Relay form state
    @State private var relayBaseURL = ""
    @State private var relayAPIKey = ""
    @State private var relayProtocol: HarnessRelayProtocol = .auto
    @State private var relayDefaultModel = ""
    @State private var relayPreserveExactURL = false
    @State private var relayClaudeAuthHeader: ClaudeRelayAuthHeader = .auto
    @State private var relayClaudeDisableBetas = false
    @State private var relayCodexWebSearch: CodexWebSearchMode = .auto
    @State private var showRelayAdvanced = false
    @State private var relayBusy = false
    @State private var refreshingRelayModels = false

    private var spec: HarnessSpec { HarnessCatalog.spec(for: kind)! }
    private var status: HarnessStatus { model.harness(kind) }
    private var login: HarnessLogin? { model.harnessLogin?.kind == kind ? model.harnessLogin : nil }
    private var supportsRelay: Bool { HarnessRelayProtocol.supportsRelay(for: kind) }

    private var isFailed: Bool {
        if case .failed = status.install { return true }
        return false
    }

    private var draftRelayConfig: HarnessRelayConfig {
        HarnessRelayConfig(
            enabled: status.relay?.enabled ?? false,
            baseURL: relayBaseURL,
            protocolOverride: relayProtocol,
            defaultModel: relayDefaultModel,
            preserveExactURL: relayPreserveExactURL,
            claudeAuthHeader: relayClaudeAuthHeader,
            claudeDisableExperimentalBetas: relayClaudeDisableBetas,
            codexWebSearch: relayCodexWebSearch,
            resolvedProtocol: status.relay?.resolvedProtocol,
            discoveredModels: status.relay?.discoveredModels ?? []
        )
    }

    private var liveRelayPreview: ResolvedRelaySpec? {
        try? HarnessRelayResolver.resolve(
            for: kind,
            config: draftRelayConfig,
            apiKey: relayAPIKey.isEmpty ? "placeholder" : relayAPIKey
        )
    }

    private var canSaveRelay: Bool {
        let hasURL = !relayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasKey = !relayAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || status.hasStoredRelayKey
        return hasURL && hasKey && !relayBusy && !model.isDemo
    }

    var body: some View {
        Form {
            installSection
            if (status.install.isBusy && status.install != .checking) || (isFailed && !model.terminal.lines.isEmpty) {
                TerminalTailSection(title: theme.tr("安装输出", "Install Output"))
            }
            if supportsRelay {
                connectionModeSection
            }
            if !supportsRelay || connectionTab == .login {
                authSection
                if let login { LoginPanel(login: login, code: $code) }
                if let api = spec.apiKey { apiKeySection(api) }
            } else {
                relaySection
            }
        }
        .themedForm(theme)
        .navigationTitle(spec.binary)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !didInitTab {
                didInitTab = true
                loadRelayDraftFromStatus()
                connectionTab = (supportsRelay && status.isRelayActive) ? .relay : .login
            }
        }
        .onChange(of: status.relay?.enabled) { _, _ in
            loadRelayDraftFromStatus()
        }
        .confirmationDialog(theme.tr("卸载 \(spec.binary)？", "Uninstall \(spec.binary)?"), isPresented: $confirmUninstall, titleVisibility: .visible) {
            Button(theme.tr("卸载", "Uninstall"), role: .destructive) { model.uninstallHarness(kind) }
        } message: {
            Text(theme.tr("只删除 CLI 本身；登录凭据与中转站配置保留在虚拟机里，钥匙串中的密钥也不受影响。",
                          "Removes only the CLI binary; credentials, relay settings, and Keychain keys remain untouched."))
        }
        .fileImporter(
            isPresented: $showArchiveImporter,
            allowedContentTypes: [.gzip, .archive, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    model.importHarnessArchive(kind, fileURL: url)
                }
            case .failure(let error):
                model.show(.error, theme.tr("选择压缩包失败：\(error.localizedDescription)", "Failed to select archive: \(error.localizedDescription)"))
            }
        }
    }

    private func loadRelayDraftFromStatus() {
        guard let cfg = status.relay else { return }
        if relayBaseURL.isEmpty || !cfg.baseURL.isEmpty {
            relayBaseURL = cfg.baseURL
        }
        relayProtocol = cfg.protocolOverride
        relayDefaultModel = cfg.defaultModel
        relayPreserveExactURL = cfg.preserveExactURL
        relayClaudeAuthHeader = cfg.claudeAuthHeader
        relayClaudeDisableBetas = cfg.claudeDisableExperimentalBetas
        relayCodexWebSearch = cfg.codexWebSearch
    }

    private var connectionModeSection: some View {
        Section {
            Picker(theme.tr("连接方式", "Connection Mode"), selection: $connectionTab) {
                Text(spec.loginMethods.isEmpty
                     ? theme.tr("官方 API Key", "Official Key")
                     : theme.tr("登录", "Sign In"))
                    .tag(ConnectionTab.login)
                Text(theme.tr("中转站", "Relay"))
                    .tag(ConnectionTab.relay)
            }
            .pickerStyle(.segmented)
            .themedRow(theme)
        } header: {
            Text(theme.tr("连接方式", "Connection"))
        }
    }

    private var relaySection: some View {
        Section {
            HStack {
                Text(theme.tr("中转状态", "Relay Status"))
                Spacer()
                if status.isRelayActive {
                    Text(theme.tr("已启用", "Active"))
                        .font(theme.mono(0.76, weight: .semibold))
                        .foregroundStyle(theme.success)
                } else {
                    Text(theme.tr("未启用", "Inactive"))
                        .font(theme.mono(0.76))
                        .foregroundStyle(theme.muted)
                }
            }
            .themedRow(theme)

            if status.isRelayActive, case .loggedIn(let summary) = status.auth {
                Text(summary)
                    .font(theme.mono(0.76))
                    .foregroundStyle(theme.muted)
                    .themedRow(theme)
            }

            if status.isRelayActive {
                let discoveredCount = status.relay?.discoveredModels.count ?? 0
                NavigationLink {
                    SearchableModelPickerView(
                        provider: kind,
                        extraModels: [],
                        selectedValue: $relayDefaultModel,
                        preferRawIDs: true
                    )
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(theme.tr("中转模型列表", "Relay Models"))
                            if !relayDefaultModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(theme.tr("默认：\(relayDefaultModel)", "Default: \(relayDefaultModel)"))
                                    .font(theme.mono(0.72))
                                    .foregroundStyle(theme.muted)
                            }
                        }
                        Spacer()
                        Text(discoveredCount > 0
                             ? theme.tr("已获取 \(discoveredCount) 个", "\(discoveredCount) models")
                             : theme.tr("未获取", "Not fetched"))
                            .font(theme.mono(0.76))
                            .foregroundStyle(discoveredCount > 0 ? theme.primary : theme.muted)
                    }
                }
                .themedRow(theme)

                Button {
                    refreshingRelayModels = true
                    Task {
                        _ = await model.refreshHarnessRelayModels(kind)
                        refreshingRelayModels = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if refreshingRelayModels {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(theme.tr("刷新中转模型列表", "Refresh Relay Models"))
                    }
                }
                .disabled(refreshingRelayModels || model.isDemo)
                .themedRow(theme)
            }

            TextField(theme.tr("基础 URL（如 https://api.example.com）", "Base URL (e.g. https://api.example.com)"), text: $relayBaseURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .themedRow(theme)

            SecureField(
                status.hasStoredRelayKey
                    ? theme.tr("API Key（已保存，留空沿用或输入新值）", "API Key (saved — leave blank to keep)")
                    : theme.tr("API Key（如 sk-…）", "API Key (e.g. sk-…)"),
                text: $relayAPIKey
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .themedRow(theme)

            DisclosureGroup(theme.tr("高级选项", "Advanced Options"), isExpanded: $showRelayAdvanced) {
                let supported = HarnessRelayProtocol.supportedProtocols(for: kind)
                Picker(theme.tr("协议", "Protocol"), selection: $relayProtocol) {
                    ForEach(supported) { p in
                        Text(theme.tr(p.label, p.englishLabel)).tag(p)
                    }
                }
                if kind == .claudeCode {
                    Picker(theme.tr("鉴权方式", "Auth Header"), selection: $relayClaudeAuthHeader) {
                        ForEach(ClaudeRelayAuthHeader.allCases) { h in
                            Text(theme.tr(h.label, h.englishLabel)).tag(h)
                        }
                    }
                    Toggle(theme.tr("禁用实验性 Beta 头", "Disable Experimental Betas"), isOn: $relayClaudeDisableBetas)
                }
                if kind == .codex {
                    Picker(theme.tr("内置 web_search", "Hosted web_search"), selection: $relayCodexWebSearch) {
                        ForEach(CodexWebSearchMode.allCases) { m in
                            Text(theme.tr(m.label, m.englishLabel)).tag(m)
                        }
                    }
                }
                TextField(theme.tr("默认模型（可选，留空自动）", "Default model (optional)"), text: $relayDefaultModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                NavigationLink {
                    SearchableModelPickerView(
                        provider: kind,
                        extraModels: [],
                        selectedValue: $relayDefaultModel,
                        preferRawIDs: true
                    )
                } label: {
                    let count = (status.relay?.discoveredModels.isEmpty == false)
                        ? (status.relay?.discoveredModels.count ?? 0)
                        : kind.suggestedModels.count
                    HStack {
                        Text(theme.tr("从模型列表选择默认模型", "Pick Default Model"))
                        Spacer()
                        Text(theme.tr("共 \(count) 个", "\(count)"))
                            .font(theme.mono(0.76))
                            .foregroundStyle(theme.muted)
                    }
                }
                Toggle(theme.tr("保持原始 URL（不自动补全路径）", "Preserve Exact URL"), isOn: $relayPreserveExactURL)

                if let preview = liveRelayPreview {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(theme.tr("生效预览", "Resolved Preview"))
                            .font(theme.mono(0.72, weight: .semibold))
                            .foregroundStyle(theme.muted)
                        Text("\(preview.configFilePath)")
                            .font(theme.mono(0.72))
                            .foregroundStyle(theme.muted)
                        Text("\(preview.effectiveProtocol.shortTag) · \(preview.effectiveURL)")
                            .font(theme.mono(0.72))
                            .foregroundStyle(theme.text)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 4)
                }
            }
            .themedRow(theme)

            HStack(spacing: 10) {
                Button {
                    relayBusy = true
                    let cfg = draftRelayConfig
                    let enteredKey = relayAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        let ok = await model.saveHarnessRelay(kind, config: cfg, apiKey: enteredKey.isEmpty ? nil : enteredKey)
                        relayBusy = false
                        if ok { relayAPIKey = "" }
                    }
                } label: {
                    if relayBusy {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(theme.tr("应用中…", "Applying…"))
                        }
                    } else {
                        Text(status.isRelayActive
                             ? theme.tr("更新中转配置", "Update Relay")
                             : theme.tr("启用中转站", "Enable Relay"))
                    }
                }
                .buttonStyle(.tuiPrimary)
                .disabled(!canSaveRelay)

                if status.isRelayActive {
                    Button(theme.tr("停用", "Disable")) {
                        relayBusy = true
                        Task {
                            _ = await model.disableHarnessRelay(kind, clearSavedConfig: false)
                            relayBusy = false
                        }
                    }
                    .buttonStyle(.tuiDanger)
                    .disabled(relayBusy || model.isDemo)
                }
            }
            .themedRow(theme)
        } header: {
            Text(theme.tr("中转站配置", "Relay Configuration"))
        } footer: {
            Text(theme.tr(
                "仅需填写基础 URL 与 API Key，协议与路径格式将自动推断。仅修改 \(HarnessRelayResolver.configFileDescription(for: kind))，不运行本地代理。",
                "Only Base URL and API Key are required; protocol and URL path are inferred automatically. Modifies only \(HarnessRelayResolver.configFileDescription(for: kind)) with no local proxy."
            ))
        }
    }

    private var installSection: some View {
        Section {
            HStack {
                Text(theme.tr("状态", "Status"))
                Spacer()
                InstallBadge(install: status.install)
            }
            .themedRow(theme)
            if case .failed(let why) = status.install {
                Text(why).font(theme.mono(0.78)).foregroundStyle(theme.error).themedRow(theme)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    switch status.install {
                    case .installed:
                        Button(theme.tr("更新到最新", "Update")) { model.installHarness(kind) }.buttonStyle(.tui)
                        Button(theme.tr("卸载", "Uninstall")) { confirmUninstall = true }.buttonStyle(.tuiDanger)
                    case .failed:
                        Button(theme.tr("重新安装 \(spec.binary)", "Reinstall \(spec.binary)")) { model.installHarness(kind) }.buttonStyle(.tuiPrimary)
                        Button(theme.tr("卸载", "Uninstall")) { confirmUninstall = true }.buttonStyle(.tuiDanger)
                    case .installing, .uninstalling, .checking:
                        ProgressView().controlSize(.small)
                        Text(status.install == .checking ? theme.tr("检测中…", "Checking…") : theme.tr("运行中，输出见下方", "Running — see output below")).foregroundStyle(theme.muted)
                    default:
                        Button(theme.tr("在线安装 \(spec.binary)", "Install \(spec.binary)")) { model.installHarness(kind) }.buttonStyle(.tuiPrimary)
                    }
                }
                if spec.archiveInstallScript != nil, !status.install.isBusy {
                    Button {
                        showArchiveImporter = true
                    } label: {
                        Label(theme.tr("从文件管理器导入压缩包 (.tar.gz)", "Import Local Archive (.tar.gz)"), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.tuiPrimary)
                }
            }
            .disabled(model.isDemo)
            .themedRow(theme)
        } header: {
            Text("\(spec.summary) · \(spec.vendor)")
        } footer: {
            Text(spec.installNote + "。")
        }
    }

    private var authSection: some View {
        Section {
            if status.isRelayActive {
                VStack(alignment: .leading, spacing: 6) {
                    Text(theme.tr("当前正在使用中转站模式。若要切回官方登录，请停用中转站或直接发起下方登录。",
                                  "Relay mode is currently active. Disable Relay or start an official sign-in below to switch back."))
                        .font(theme.mono(0.76))
                        .foregroundStyle(theme.warning)
                    Button(theme.tr("停用中转站并切回官方", "Disable Relay & Use Official")) {
                        Task { _ = await model.disableHarnessRelay(kind, clearSavedConfig: false) }
                    }
                    .buttonStyle(.tui)
                    .disabled(model.isDemo)
                }
                .themedRow(theme)
            }
            HStack {
                Text(theme.tr("登录", "Sign-In"))
                Spacer()
                AuthBadge(auth: status.auth)
            }
            .themedRow(theme)
            if case .loggedIn(let d) = status.auth {
                Text(d).font(theme.mono(0.78)).foregroundStyle(theme.muted).themedRow(theme)
            }
            if login?.isActive != true {
                ForEach(spec.loginMethods) { method in
                    Button {
                        code = ""
                        model.startHarnessLogin(kind, method: method)
                    } label: {
                        HStack {
                            Image(systemName: "person.badge.key")
                            Text(method.label)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(theme.muted)
                        }
                    }
                    .disabled(!status.install.isInstalled || model.isDemo)
                    .themedRow(theme)
                }
            }
            if status.auth.isLoggedIn || status.hasStoredAPIKey {
                Button(theme.tr("退出登录", "Sign Out"), role: .destructive) { model.logoutHarness(kind) }.themedRow(theme)
            }
        } header: {
            Text(theme.tr("账号", "Account"))
        } footer: {
            if !status.install.isInstalled && !spec.loginMethods.isEmpty {
                Text(theme.tr("先安装 \(spec.binary) 才能登录。", "Install \(spec.binary) first before signing in."))
            } else if spec.loginMethods.isEmpty {
                Text(theme.tr("\(spec.binary) 使用 API Key 鉴权。", "\(spec.binary) authenticates via API Key."))
            }
        }
    }

    private func apiKeySection(_ api: HarnessAPIKeySpec) -> some View {
        Section {
            SecureField(status.hasStoredAPIKey ? theme.tr("已保存（输入新值以替换）", "Saved (enter new value to replace)") : api.placeholder, text: $apiKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .themedRow(theme)
            HStack(spacing: 10) {
                Button(theme.tr("保存", "Save")) {
                    model.saveHarnessKey(kind, key: apiKey)
                    apiKey = ""
                }
                .buttonStyle(.tuiPrimary)
                .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty || model.isDemo)
                if status.hasStoredAPIKey {
                    Button(theme.tr("清除", "Clear")) { model.saveHarnessKey(kind, key: nil) }.buttonStyle(.tuiDanger)
                }
            }
            .themedRow(theme)
        } header: {
            Text(api.label)
        } footer: {
            Text(api.injectIntoEnvironment
                 ? theme.tr("保存在 iOS 钥匙串，启动 \(spec.binary) 时作为 \(api.envVar) 注入。", "Stored in iOS Keychain and injected as \(api.envVar) when launching \(spec.binary).")
                 : theme.tr("保存在 iOS 钥匙串，并通过 \(spec.binary) 自身的登录命令写入虚拟机。", "Stored in iOS Keychain and written via \(spec.binary)'s login command."))
        }
    }
}

// MARK: - Login panel

private struct LoginPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let login: HarnessLogin
    @Binding var code: String

    var body: some View {
        Section {
            phaseRow
            if login.isActive {
                Text(login.method.hint).font(theme.mono(0.78)).foregroundStyle(theme.muted).themedRow(theme)
                if let userCode = login.userCode {
                    HStack {
                        Text(theme.tr("一次性代码", "Device Code")).foregroundStyle(theme.muted)
                        Spacer()
                        Text(userCode).font(theme.mono(1.05, weight: .bold)).foregroundStyle(theme.primary).textSelection(.enabled)
                        Button { UIPasteboard.general.string = userCode } label: { Image(systemName: "doc.on.doc") }
                    }
                    .themedRow(theme)
                }
                if login.urls.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(theme.tr("等待 CLI 输出登录链接…", "Waiting for CLI sign-in URL…")).foregroundStyle(theme.muted)
                    }
                    .themedRow(theme)
                }
                ForEach(Array(login.urls.reversed().enumerated()), id: \.offset) { i, url in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(url.host ?? url.absoluteString)
                            .font(theme.mono(0.8, weight: .semibold))
                        Text(url.absoluteString).font(theme.mono(0.68)).foregroundStyle(theme.muted).lineLimit(2)
                        HStack(spacing: 10) {
                            Button(i == 0 ? theme.tr("打开登录页", "Open Sign-In Page") : theme.tr("打开", "Open")) { model.openAuthURL(url) }
                                .buttonStyle(i == 0 ? .tuiPrimary : .tui)
                            Button(theme.tr("复制链接", "Copy Link")) { UIPasteboard.general.string = url.absoluteString }.buttonStyle(.tui)
                        }
                    }
                    .themedRow(theme)
                }
                HStack(spacing: 8) {
                    TextField(theme.tr("粘贴授权码 / 终端输入", "Paste auth code / terminal input"), text: $code)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(send)
                    Button(theme.tr("发送", "Send"), action: send).buttonStyle(.tui).disabled(code.isEmpty)
                }
                .themedRow(theme)
                KeyRow().themedRow(theme)
                Button(theme.tr("取消登录", "Cancel Sign-In"), role: .destructive) { model.cancelHarnessLogin() }.themedRow(theme)
            } else {
                Button(theme.tr("关闭", "Close")) { model.dismissHarnessLogin() }.themedRow(theme)
            }
        } header: {
            Text(theme.tr("登录 · \(login.method.label)", "Sign-In · \(login.method.label)"))
        }
        if login.isActive { TerminalTailSection(title: theme.tr("登录终端", "Sign-In Terminal")) }
    }

    private func send() {
        model.submitHarnessLoginInput(code)
        code = ""
    }

    @ViewBuilder private var phaseRow: some View {
        HStack(spacing: 8) {
            switch login.phase {
            case .running:
                ProgressView().controlSize(.small)
                Text(theme.tr("登录进行中，完成后自动检测", "Signing in — auto-detecting completion")).foregroundStyle(theme.text)
            case .succeeded(let d):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.success)
                Text(theme.tr("已登录：\(d)", "Signed in: \(d)")).foregroundStyle(theme.success)
            case .failed(let why):
                Image(systemName: "xmark.octagon.fill").foregroundStyle(theme.error)
                Text(why).foregroundStyle(theme.error)
            case .cancelled:
                Image(systemName: "minus.circle").foregroundStyle(theme.muted)
                Text(theme.tr("已取消", "Cancelled")).foregroundStyle(theme.muted)
            }
        }
        .themedRow(theme)
    }
}

/// Arrow / enter / escape keys for TUI prompts during login (theme pickers, menus).
private struct KeyRow: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                key("↑", "\u{1B}[A"); key("↓", "\u{1B}[B"); key("←", "\u{1B}[D"); key("→", "\u{1B}[C")
                key("enter", "\r"); key("esc", "\u{1B}"); key("tab", "\t"); key("y", "y"); key("^C", "\u{03}")
            }
        }
    }
    private func key(_ label: String, _ seq: String) -> some View {
        Button(label) { model.sendTerminalInput(seq) }.buttonStyle(.tui)
    }
}

/// The last lines of the shared PTY stream (install logs, login prompts).
struct TerminalTailSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let title: String

    var body: some View {
        Section(title) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let lines = Array(model.terminal.lines.suffix(200).enumerated())
                        ForEach(lines, id: \.offset) { i, line in
                            Text(line.isEmpty ? " " : line)
                                .font(theme.mono(0.68))
                                .foregroundStyle(theme.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(i)
                        }
                    }
                    .textSelection(.enabled)
                }
                .frame(height: 220)
                .onChange(of: model.terminal.revision) { _, _ in
                    proxy.scrollTo(min(199, model.terminal.lines.count - 1), anchor: .bottom)
                }
            }
            .themedRow(theme)
        }
    }
}

// MARK: - Guest "open URL" prompt

/// Shown when a guest process (outside a managed login) asks to open a link, e.g. `/login` in claude.
struct OpenURLPrompt: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        if let url = model.pendingOpenURL {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "link").foregroundStyle(theme.info)
                    Text(theme.tr("虚拟机请求打开链接", "Guest requested to open URL")).font(theme.mono(0.85, weight: .semibold))
                }
                Text(url.absoluteString).font(theme.mono(0.72)).foregroundStyle(theme.muted).lineLimit(3)
                HStack(spacing: 10) {
                    Button(theme.tr("打开", "Open")) { model.openAuthURL(url); model.pendingOpenURL = nil }.buttonStyle(.tuiPrimary)
                    Button(theme.tr("复制", "Copy")) { UIPasteboard.general.string = url.absoluteString }.buttonStyle(.tui)
                    Button(theme.tr("忽略", "Dismiss")) { model.pendingOpenURL = nil }.buttonStyle(.tui)
                }
            }
            .foregroundStyle(theme.text)
            .tuiPanel()
            .frame(maxWidth: 520)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
