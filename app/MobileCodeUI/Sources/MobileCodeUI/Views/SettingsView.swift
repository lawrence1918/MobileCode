import SwiftUI
import MobileCodeCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeManager.self) private var themes
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    @State private var limit = HarnessScheduler.defaultMaxActiveHarnesses
    @State private var assessment: MemoryBudgetAssessment?
    @State private var targetDiskGB = 16
    @State private var confirmReset = false
    @State private var newPort = ""

    var body: some View {
        @Bindable var themes = themes
        NavigationStack {
            Form {
                Section(theme.tr("外观与语言", "Appearance & Language")) {
                    Picker(theme.tr("语言", "Language"), selection: $themes.language) {
                        ForEach(AppLanguage.allCases) { Text($0.label).tag($0) }
                    }
                    .themedRow(theme)
                    NavigationLink { SkinGalleryView() } label: {
                        HStack {
                            Text(theme.tr("皮肤", "Skin"))
                            Spacer()
                            SkinSwatch(skin: themes.currentSkin, scheme: theme.scheme).frame(width: 64, height: 18)
                            Text(themes.currentSkin.name).foregroundStyle(theme.muted)
                        }
                    }
                    .themedRow(theme)
                    Picker(theme.tr("明暗模式", "Appearance"), selection: $themes.appearance) {
                        ForEach(AppearanceMode.allCases) { Text($0.label).tag($0) }
                    }
                    .themedRow(theme)
                }

                Section {
                    let effectiveLimit = HarnessScheduler.normalizeLimit(limit)
                    let isUnrestricted = HarnessScheduler.isUnrestricted(effectiveLimit)
                    Stepper(value: $limit, in: 1...(HarnessScheduler.maxFiniteActiveHarnesses + 1)) {
                        HStack {
                            Text(theme.tr("最大活跃 CLI", "Max Active CLIs"))
                            Spacer()
                            Text(isUnrestricted ? "Unrestricted" : "\(effectiveLimit)")
                                .foregroundStyle(isUnrestricted ? theme.warning : theme.primary)
                                .fontWeight(.bold)
                        }
                    }
                    .themedRow(theme)
                    if let assessment {
                        BudgetSummary(assessment: assessment).themedRow(theme)
                    }
                    if effectiveLimit != model.maxActiveHarnesses {
                        Button(isUnrestricted
                               ? theme.tr("应用：不限制 (Unrestricted)", "Apply: Unrestricted")
                               : theme.tr("应用上限 \(effectiveLimit)", "Apply Limit (\(effectiveLimit))")) {
                            Task { await model.applyMaxActive(effectiveLimit) }
                        }
                        .foregroundStyle(assessment?.warningLevel == .danger ? theme.error : theme.primary)
                        .themedRow(theme)
                    }
                } header: {
                    Text(theme.tr("并发调度", "Concurrency Scheduler"))
                } footer: {
                    Text(theme.tr(
                        "默认同时活跃 4 个会话；超过 8 后自动切换为 Unrestricted（不限制，不再自动冻结旧会话）。超过有限上限时，最早活跃的 guest CLI 会被 SIGSTOP 冻结。",
                        "Defaults to 4 concurrent active sessions; values above 8 switch to Unrestricted (no automatic SIGSTOP freezing). When exceeding a finite cap, the least-recently-used guest CLI is paused via SIGSTOP."
                    ))
                }

                RuntimeModeSection(
                    runtimeMode: Binding(
                        get: { model.defaultRuntimeMode },
                        set: { model.setDefaultRuntimeMode($0) }
                    ),
                    headerTitle: theme.tr("默认权限模式", "Default Permissions")
                )

                Section {
                    NavigationLink { HarnessListView() } label: {
                        HStack {
                            Text(theme.tr("安装、登录与中转", "Install, Sign In & Relay"))
                            Spacer()
                            let installed = HarnessCatalog.all.filter { model.harness($0.kind).install.isInstalled }.count
                            Text(theme.tr("\(installed)/\(HarnessCatalog.all.count) 已安装", "\(installed)/\(HarnessCatalog.all.count) installed"))
                                .foregroundStyle(theme.muted)
                        }
                    }
                    .themedRow(theme)
                } header: {
                    Text("Agent Harness")
                } footer: {
                    Text("claude · codex · agy (Antigravity) · dsh (DeepSeek Harness) · opencode")
                }

                Section("Native API") {
                    NavigationLink(theme.tr("模型与密钥", "Model & API Key")) { NativeAPISettingsView() }.themedRow(theme)
                }

                Section(theme.tr("端口转发 · 预览", "Port Forwarding · Preview")) {
                    ForEach(model.portRules) { rule in
                        Button { dismiss(); model.openPreview(rule) } label: {
                            HStack {
                                Text(verbatim: "guest :\(rule.guestPort)")
                                Image(systemName: "arrow.right").foregroundStyle(theme.muted)
                                Text(verbatim: "127.0.0.1:\(rule.hostPort)").foregroundStyle(theme.muted)
                                Spacer()
                                Text(rule.purpose.rawValue).foregroundStyle(theme.muted)
                            }
                        }
                        .themedRow(theme)
                    }
                    HStack {
                        TextField(theme.tr("容器端口，例如 3000", "Guest port, e.g. 3000"), text: $newPort).keyboardType(.numberPad)
                        Button(theme.tr("转发", "Forward")) {
                            if let p = UInt16(newPort) { Task { await model.forwardPort(p) }; newPort = ""; dismiss() }
                        }
                        .disabled(UInt16(newPort) == nil)
                    }
                    .themedRow(theme)
                }

                Section {
                    if let disk = model.dataDisk {
                        if disk.mounted {
                            MemoryMeter(
                                used: disk.guestUsedMB,
                                total: max(1, disk.guestTotalMB),
                                pressure: disk.guestTotalMB > 0 && Double(disk.guestUsedMB) / Double(disk.guestTotalMB) > 0.85 ? .critical : .normal,
                                label: theme.tr("/data 已用", "/data used")
                            )
                            .themedRow(theme)
                        }
                        HStack {
                            Text(theme.tr("iOS 实际占用（稀疏）", "iOS Physical Size (Sparse)"))
                            Spacer()
                            Text(verbatim: "\(disk.hostAllocatedMB) MB / \(disk.virtualCapacityGB) GB")
                                .foregroundStyle(theme.text)
                        }
                        .themedRow(theme)
                        if disk.mounted {
                            HStack {
                                Text(theme.tr("已装 CLI · 缓存", "CLIs · Caches"))
                                Spacer()
                                Text(theme.tr("CLI ~\(disk.cliUsedMB) MB · 缓存 ~\(disk.cacheUsedMB) MB",
                                              "CLIs ~\(disk.cliUsedMB) MB · Cache ~\(disk.cacheUsedMB) MB"))
                                    .foregroundStyle(theme.muted)
                            }
                            .themedRow(theme)
                        }
                    } else {
                        HStack {
                            Text(theme.tr("数据盘状态", "Data Disk Status"))
                            Spacer()
                            Text(model.isDemo ? theme.tr("演示模式", "Demo mode") : theme.tr("正在检测…", "Checking…"))
                                .foregroundStyle(theme.muted)
                        }
                        .themedRow(theme)
                    }

                    Picker(theme.tr("数据盘虚拟上限", "Virtual Capacity"), selection: $targetDiskGB) {
                        ForEach(VMConfiguration.dataDiskPresetsGB, id: \.self) { gb in
                            Text(gb < model.dataDiskSizeGB
                                 ? theme.tr("\(gb) GB（不可缩容）", "\(gb) GB (cannot shrink)")
                                 : "\(gb) GB").tag(gb)
                        }
                    }
                    .themedRow(theme)

                    if targetDiskGB > model.dataDiskSizeGB {
                        Button(model.dataDiskBusy
                               ? theme.tr("正在扩容…", "Expanding…")
                               : theme.tr("在线扩容至 \(targetDiskGB) GB", "Expand Online to \(targetDiskGB) GB")) {
                            Task { await model.expandDataDisk(toGB: targetDiskGB) }
                        }
                        .foregroundStyle(theme.primary)
                        .disabled(model.dataDiskBusy)
                        .themedRow(theme)
                    }

                    Button(model.dataDiskBusy
                           ? theme.tr("正在清理与回收空间…", "Cleaning & Trimming…")
                           : theme.tr("清理包缓存并回收空间 (fstrim)", "Clean Package Caches & Reclaim Space (fstrim)")) {
                        Task { await model.cleanDataDiskCaches() }
                    }
                    .foregroundStyle(theme.primary)
                    .disabled(model.dataDiskBusy || model.isDemo)
                    .themedRow(theme)
                } header: {
                    Text(theme.tr("组件与依赖盘 (/data)", "Components & Dependencies Disk (/data)"))
                } footer: {
                    Text(theme.tr(
                        "独立 /dev/vdb 稀疏盘（带 ext4 日志），存放 5 套 Agent CLI、登录态与 pip/uv/npm 缓存。采用 APFS 稀疏分配，写多少占多少；系统层（/dev/vda）保持 4 GiB 不变，升级底包或重置系统层时不会丢失已装 CLI。",
                        "Dedicated journaled ext4 sparse disk (/dev/vdb) storing all 5 Agent CLIs, credentials, and pip/uv/npm caches. Thin-provisioned on APFS (only written blocks consume storage); resetting the system layer (/dev/vda) keeps your CLIs and logins intact."
                    ))
                }

                Section(theme.tr("运行状态", "Runtime Status")) {
                    SystemStatusRows().themedRow(theme)
                }

                Section {
                    HStack {
                        Text(theme.tr("静默音频通道", "Silent Audio Channel"))
                        Spacer()
                        Text(audioChannelLabel)
                            .foregroundStyle(model.keepAlive.audioActive ? theme.success : (model.keepAlive.lastAudioError != nil ? theme.error : theme.muted))
                    }
                    .themedRow(theme)
                    if let audioErr = model.keepAlive.lastAudioError {
                        Text(theme.tr("音频错误：\(audioErr)", "Audio error: \(audioErr)"))
                            .font(theme.mono(0.75))
                            .foregroundStyle(theme.error)
                            .themedRow(theme)
                    }
                    HStack {
                        Text(theme.tr("定位兜底权限", "Location Fallback Auth"))
                        Spacer()
                        Text(locationAuthLabel)
                            .foregroundStyle(model.keepAlive.locationAuth.isAuthorizedForBackground ? theme.success : theme.warning)
                    }
                    .themedRow(theme)
                    if model.keepAlive.locationAuth != .always {
                        Button(locationActionLabel) {
                            model.requestBackgroundLocationPermission()
                        }
                        .foregroundStyle(theme.primary)
                        .themedRow(theme)
                    }
                } header: {
                    Text(theme.tr("熄屏与后台保活", "Screen-Off & Background Keep-Alive"))
                } footer: {
                    Text(theme.tr(
                        "VM 启动后会在前台预热超低幅（-90 dBFS）循环音频，锁屏/切后台瞬间无缝衔接，防止 iOS 挂起。建议同时授予「始终允许」低功耗基站定位（3 km 精度），当来电或刷视频打断音频时仍可维持后台运行。",
                        "Pre-warms an inaudible (-90 dBFS) looping audio session while in the foreground so locking the screen or switching apps keeps the VM running seamlessly. Granting 'Always' 3 km cell-tower location provides a fallback guard during phone calls or video playback."
                    ))
                }

                Section {
                    Button(theme.tr("重置沙盒…", "Reset Sandbox…"), role: .destructive) { confirmReset = true }
                        .themedRow(theme)
                } footer: {
                    Text(theme.tr(
                        "可仅重置 Debian 系统层（保留 /data 中的已装 CLI 与登录态），或全部清空；Documents/Workspaces 中的代码永远不受影响。",
                        "Reset only the Debian system layer (keeping CLIs & logins on /data) or wipe everything; code inside Documents/Workspaces is never touched."
                    ))
                }
            }
            .themedForm(theme)
            .navigationTitle(theme.tr("设置", "Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(theme.tr("完成", "Done")) { dismiss() } } }
            .confirmationDialog(theme.tr("选择重置范围", "Reset Scope"), isPresented: $confirmReset, titleVisibility: .visible) {
                Button(theme.tr("仅重置系统层（保留 CLI 与登录态）", "System Layer Only (Keep CLIs & Logins)")) {
                    Task { await model.resetSandbox(alsoResetDataDisk: false) }
                }
                Button(theme.tr("全部重置（含 /data 数据盘）", "Reset All (Including /data Disk)"), role: .destructive) {
                    Task { await model.resetSandbox(alsoResetDataDisk: true) }
                }
            }
            .task(id: limit) { assessment = await model.assessBudget(limit: HarnessScheduler.normalizeLimit(limit)) }
            .onAppear {
                limit = HarnessScheduler.isUnrestricted(model.maxActiveHarnesses)
                    ? (HarnessScheduler.maxFiniteActiveHarnesses + 1)
                    : model.maxActiveHarnesses
                targetDiskGB = model.dataDiskSizeGB
                Task { await model.refreshDataDisk() }
            }
        }
    }

    private var audioChannelLabel: String {
        if model.keepAlive.audioActive {
            return model.keepAlive.isEnabled ? theme.tr("后台保活中", "Active (Background)") : theme.tr("已预热待命", "Pre-warmed")
        }
        return model.keepAlive.audioInterrupted ? theme.tr("被其他音频打断", "Interrupted") : theme.tr("未启动", "Idle")
    }

    private var locationAuthLabel: String {
        switch model.keepAlive.locationAuth {
        case .always: return theme.tr("始终允许（推荐）", "Always (Recommended)")
        case .whenInUse: return theme.tr("使用期间（可升级始终）", "While Using (Upgradeable)")
        case .notDetermined: return theme.tr("未授权", "Not Authorized")
        case .denied: return theme.tr("已拒绝", "Denied")
        case .unsupported: return theme.tr("不支持", "Unsupported")
        }
    }

    private var locationActionLabel: String {
        switch model.keepAlive.locationAuth {
        case .denied: return theme.tr("前往系统设置开启定位", "Open iOS Settings for Location")
        case .whenInUse: return theme.tr("升级为「始终允许」定位", "Upgrade to 'Always' Location")
        default: return theme.tr("开启定位双保险权限", "Enable Location Fallback Permission")
        }
    }
}

struct SystemStatusRows: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("mode", model.isDemo ? "demo" : "live")
            let proc = ProcessMemorySnapshot.current()
            row("app jetsam limit", "≈\(proc.limitMB) MB / \(proc.deviceMB) MB RAM")
            row("app available", "\(proc.availableMB) MB")
            let targetVM = model.engine?.vmManager.config.memoryMB ?? VMConfiguration.recommendedMemoryMB(processLimitMB: proc.limitMB)
            row("vm allocated", "\(targetVM) MB (=(limit−500)×0.6)")
            if let g = model.guestInfo {
                row("kernel", g.kernelRelease)
                row("boot", "\(g.bootDurationMs) ms")
                row("protocol", g.protocolVersion)
            }
            if let m = model.memory {
                MemoryMeter(used: m.guestUsedMB, total: max(1, m.guestTotalMB), pressure: m.pressureLevel, label: "guest ram")
                row("zram", "\(m.guestZramUsedMB) MB → \(m.guestZramCompressedMB) MB")
                row("host footprint", "\(m.hostFootprintMB) MB (avail \(m.hostAvailableMB) MB)")
                row("pressure", m.pressureLevel.rawValue)
            }
            row("keep-alive", model.keepAlive.isEnabled
                ? "bg · audio \(model.keepAlive.audioActive ? "on" : "off") · loc \(model.keepAlive.locationFallbackActive ? "on" : "off")"
                : (model.keepAlive.isAudioPrewarmed ? "prewarmed (audio ready · loc \(model.keepAlive.locationAuth.rawValue))" : "idle"))
        }
        .font(theme.mono(0.8))
        .padding(.vertical, 4)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(theme.muted)
            Spacer()
            Text(v).foregroundStyle(theme.text).lineLimit(1)
        }
    }
}

struct NativeAPISettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var backend: NativeAPIBackendKind = .openRouter
    @State private var endpoint = "https://openrouter.ai/api/v1/chat/completions"
    @State private var modelID = "deepseek/deepseek-chat"
    @State private var apiKey = ""
    @State private var maxIterations = 12

    var body: some View {
        Form {
            Section {
                Picker(theme.tr("后端", "Backend"), selection: $backend) {
                    ForEach(NativeAPIBackendKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .themedRow(theme)
                TextField("Endpoint", text: $endpoint)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .themedRow(theme)
                HStack {
                    TextField(theme.tr("模型", "Model"), text: $modelID).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Menu {
                        ForEach(AgentProviderKind.nativeAPI.suggestedModels, id: \.self) { m in Button(m) { modelID = m } }
                    } label: { Image(systemName: "chevron.up.chevron.down") }
                }
                .themedRow(theme)
                SecureField(theme.tr("API Key（保存在钥匙串）", "API Key (stored in Keychain)"), text: $apiKey).themedRow(theme)
                Stepper(theme.tr("最大迭代 \(maxIterations)", "Max Iterations: \(maxIterations)"), value: $maxIterations, in: 1...40).themedRow(theme)
            } footer: {
                Text(theme.tr(
                    "零容器开销：在 Swift 宿主内运行工具循环，文件工具直读 worktree，shell 通过 Channel 1 下发。",
                    "Zero container overhead: runs the tool loop natively in Swift, reads worktree files directly, and runs shell commands over Channel 1."
                ))
            }
            Section {
                Button(theme.tr("保存", "Save")) {
                    guard let url = URL(string: endpoint) else { return }
                    model.saveNativeConfig(NativeAgentConfig(backend: backend, endpointURL: url, apiKey: apiKey,
                                                             modelID: modelID, maxIterations: maxIterations))
                }
                .themedRow(theme)
            }
        }
        .themedForm(theme)
        .navigationTitle("Native API")
        .onAppear {
            if let c = model.nativeConfig {
                backend = c.backend
                endpoint = c.endpointURL.absoluteString
                modelID = c.modelID
                apiKey = c.apiKey
                maxIterations = c.maxIterations
            }
        }
    }
}
