import SwiftUI
import MobileCodeCore

/// Shared themed form styling for sheets.
extension View {
    func themedForm(_ theme: Theme) -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(theme.bg)
            .font(theme.mono(0.92))
            .foregroundStyle(theme.text)
            .toolbarBackground(theme.panel, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }

    func themedRow(_ theme: Theme) -> some View {
        listRowBackground(theme.panel)
    }
}

struct ProviderOption: View {
    @Environment(\.theme) private var theme
    let provider: AgentProviderKind
    let selected: Bool
    /// Install / sign-in state for guest CLIs (nil hides the hint, e.g. in demo mode).
    var status: HarnessStatus? = nil

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: provider.symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(provider.tint(theme))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.displayName).font(theme.mono(0.9, weight: .semibold)).foregroundStyle(theme.text)
                HStack(spacing: 6) {
                    Text(verbatim: "~\(provider.estimatedMemoryMB) MB")
                    if provider.usesACP { Text("· ACP") }
                    else if provider.requiresGuestHarnessProcess { Text("· guest CLI") }
                    else { Text(theme.tr("· 轻量", "· lightweight")) }
                    if let status {
                        if case .failed = status.install {
                            Text(theme.tr("· 需重装", "· reinstall needed")).foregroundStyle(theme.error)
                        } else if !status.install.isInstalled {
                            Text(theme.tr("· 未安装", "· not installed")).foregroundStyle(theme.warning)
                        } else if case .loggedOut = status.auth {
                            Text(theme.tr("· 未登录", "· signed out")).foregroundStyle(theme.warning)
                        }
                    }
                }
                .font(theme.mono(0.72)).foregroundStyle(theme.muted)
            }
            Spacer()
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(selected ? theme.primary : theme.border)
        }
        .contentShape(Rectangle())
    }
}

struct NewSessionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var repo: URL?
    @State private var provider: AgentProviderKind = .claudeCode
    @State private var modelID = ""
    @State private var effort = ""
    @State private var runtimeMode: AgentRuntimeMode = .approvalRequired
    @State private var isolated = true
    @State private var creating = false
    @State private var createError: String?
    @State private var budget: MemoryBudgetAssessment?
    @State private var didInit = false
    @State private var newRepoName = ""
    @State private var creatingRepo = false
    @State private var userPickedProvider = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(theme.tr("标题，例如：修复登录页闪烁", "Title, e.g. Fix login flicker"), text: $title).themedRow(theme)
                    if model.repositories.isEmpty {
                        Text(theme.tr("Workspaces 里还没有 Git 仓库", "No Git repositories in Workspaces yet")).foregroundStyle(theme.warning).themedRow(theme)
                    } else {
                        Picker(theme.tr("仓库", "Repository"), selection: $repo) {
                            ForEach(model.repositories, id: \.self) { url in
                                Text(url.lastPathComponent).tag(Optional(url))
                            }
                        }
                        .themedRow(theme)
                    }
                    HStack(spacing: 8) {
                        TextField(theme.tr("新建仓库名，例如 my-app", "New repo name, e.g. my-app"), text: $newRepoName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit(createRepo)
                        Button(creatingRepo ? theme.tr("创建中…", "Creating…") : theme.tr("新建仓库", "New Repo"), action: createRepo)
                            .buttonStyle(.tui)
                            .disabled(newRepoName.trimmingCharacters(in: .whitespaces).isEmpty || creatingRepo)
                    }
                    .themedRow(theme)
                    Toggle(theme.tr("独立 Git Worktree", "Isolated Git Worktree"), isOn: $isolated).themedRow(theme)
                } header: {
                    Text(theme.tr("任务", "Task"))
                } footer: {
                    Text(theme.tr(
                        (isolated ? "将在 Workspaces/.worktrees/ 下创建分支 mobilecode/<session>。" : "直接在仓库主工作区运行。")
                        + "也可以在「文件」App →「在我的 iPhone/iPad 上」→ MobileCode → Workspaces 中放入已有仓库。",
                        (isolated ? "Creates an isolated branch mobilecode/<session> under Workspaces/.worktrees/." : "Runs directly in the main repository workspace.")
                        + " You can also copy existing repos into Files → On My iPhone/iPad → MobileCode → Workspaces."
                    ))
                }

                Section("Agent") {
                    ForEach(AgentProviderKind.allCases, id: \.self) { p in
                        ProviderOption(provider: p, selected: p == provider, status: harnessHint(p))
                            .onTapGesture { userPickedProvider = true; provider = p; modelID = ""; effort = ""; createError = nil }
                            .themedRow(theme)
                    }
                }
                ModelEffortSection(provider: provider, modelID: $modelID, effort: $effort)
                if provider != .interactiveShell {
                    RuntimeModeSection(runtimeMode: $runtimeMode)
                }

                if let st = harnessHint(provider), !st.install.isInstalled {
                    Section {
                        NavigationLink { HarnessDetailView(kind: provider) } label: {
                            if case .failed(let why) = st.install {
                                Text(theme.tr("\(provider.shortName) 异常：\(why) —— 前往重装", "\(provider.shortName) error: \(why) — Reinstall")).foregroundStyle(theme.error)
                            } else {
                                Text(theme.tr("\(provider.shortName) 尚未安装 —— 前往安装", "\(provider.shortName) is not installed — Install")).foregroundStyle(theme.warning)
                            }
                        }
                        .themedRow(theme)
                    }
                }

                if let createError {
                    Section(theme.tr("创建失败", "Creation Failed")) {
                        Text(createError)
                            .font(theme.mono(0.8))
                            .foregroundStyle(theme.error)
                            .textSelection(.enabled)
                            .themedRow(theme)
                        if HarnessCatalog.spec(for: provider) != nil {
                            NavigationLink { HarnessDetailView(kind: provider) } label: {
                                Text(theme.tr("检查 \(provider.shortName) 安装与登录状态", "Check \(provider.shortName) install & sign-in")).foregroundStyle(theme.primary)
                            }
                            .themedRow(theme)
                        }
                    }
                }

                if provider.requiresGuestHarnessProcess, let budget {
                    Section(theme.tr("内存预估", "Memory Forecast")) {
                        BudgetSummary(assessment: budget, adding: provider).themedRow(theme)
                    }
                }

                if let reason = blockReason {
                    Section {
                        Label(reason, systemImage: "info.circle").foregroundStyle(theme.warning).themedRow(theme)
                    }
                }
            }
            .themedForm(theme)
            .navigationTitle(theme.tr("新建会话", "New Session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(theme.tr("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? theme.tr("创建中…", "Creating…") : theme.tr("创建", "Create")) {
                        guard let repo else { return }
                        creating = true
                        createError = nil
                        Task {
                            let err = await model.createSession(title: title.isEmpty ? theme.tr("新会话", "New Session") : title, repository: repo, provider: provider,
                                                                modelID: modelID.isEmpty ? nil : modelID,
                                                                effort: effort.isEmpty ? nil : effort,
                                                                runtimeMode: runtimeMode, isolated: isolated)
                            creating = false
                            if let err {
                                createError = err
                            } else {
                                dismiss()
                            }
                        }
                    }
                    .disabled(blockReason != nil || creating)
                }
            }
            .task {
                model.refreshRepositories()
                if !didInit {
                    didInit = true
                    repo = repo ?? model.repositories.first
                    provider = defaultProvider()
                    modelID = ""
                    runtimeMode = model.defaultRuntimeMode
                }
                budget = await model.assessBudget(limit: model.maxActiveHarnesses)
            }
            .onChange(of: model.harnessStatus) { _, _ in
                if !userPickedProvider {
                    provider = defaultProvider()
                }
            }
        }
    }
}

extension NewSessionSheet {
    /// Why "创建" is unavailable, shown under the form; nil when a session can be created.
    var blockReason: String? {
        if repo == nil { return theme.tr("先选择或新建一个 Git 仓库", "Select or create a Git repository first") }
        if let st = harnessHint(provider), !st.install.isInstalled {
            if case .failed(let why) = st.install {
                return theme.tr("\(provider.shortName) 无法运行：\(why)", "\(provider.shortName) unavailable: \(why)")
            }
            return theme.tr("\(provider.shortName) 尚未安装：在 设置 → Agent Harness 中安装，或改选 Debian Shell",
                            "\(provider.shortName) is not installed: install it in Settings → Agent Harness, or choose Debian Shell")
        }
        return nil
    }

    /// First installed guest CLI, else the Debian shell (always available); claude in demo mode.
    func defaultProvider() -> AgentProviderKind {
        if model.isDemo { return .claudeCode }
        if let installed = HarnessCatalog.all.first(where: { model.harness($0.kind).install.isInstalled }) {
            return installed.kind
        }
        return .interactiveShell
    }

    func createRepo() {
        let name = newRepoName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !creatingRepo else { return }
        creatingRepo = true
        Task {
            if let url = await model.createRepository(named: name) {
                repo = url
                newRepoName = ""
                if title.isEmpty { title = name }
            }
            creatingRepo = false
        }
    }

    /// Known install state of a guest CLI; nil in demo mode or before the first status check.
    func harnessHint(_ p: AgentProviderKind) -> HarnessStatus? {
        guard !model.isDemo, HarnessCatalog.spec(for: p) != nil else { return nil }
        let st = model.harness(p)
        switch st.install {
        case .unknown, .checking: return nil
        default: return st
        }
    }
}

struct BudgetSummary: View {
    @Environment(\.theme) private var theme
    let assessment: MemoryBudgetAssessment
    var adding: AgentProviderKind?

    var body: some View {
        let color: Color = switch assessment.warningLevel {
        case .safe: theme.success
        case .caution: theme.warning
        case .danger: theme.error
        }
        VStack(alignment: .leading, spacing: 10) {
            BudgetBar(assessment: assessment)
            HStack {
                Text(assessment.isUnrestricted
                     ? theme.tr("当前占用预估", "Active Estimate")
                     : theme.tr("峰值预估", "Peak Estimate")).foregroundStyle(theme.muted)
                Spacer()
                Text(verbatim: "\(assessment.estimatedPeakTotalMB) MB / \(assessment.vmMemoryLimitMB) MB + zram \(assessment.zramCapacityMB) MB")
                    .foregroundStyle(color)
            }
            .font(theme.mono(0.78))
            if let adding, !assessment.isUnrestricted, assessment.currentActiveCount >= assessment.maxActiveHarnesses {
                Text(theme.tr(
                    "活跃 CLI 已达上限 \(assessment.maxActiveHarnesses)，启动 \(adding.shortName) 将冻结 (SIGSTOP) 最早的会话。",
                    "Active CLI limit (\(assessment.maxActiveHarnesses)) reached; launching \(adding.shortName) will SIGSTOP the oldest session."
                ))
                    .font(theme.mono(0.78)).foregroundStyle(theme.warning)
            }
            if let msg = assessment.warningMessage {
                Text(msg).font(theme.mono(0.78)).foregroundStyle(color)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Stacked bar: base OS · active harnesses · worst-case headroom, against the VM limit.
struct BudgetBar: View {
    @Environment(\.theme) private var theme
    let assessment: MemoryBudgetAssessment

    var body: some View {
        let total = Double(max(assessment.vmMemoryLimitMB + assessment.zramCapacityMB / 2, assessment.estimatedPeakTotalMB))
        let base = Double(assessment.estimatedBaseOSMB) / total
        let active = Double(assessment.estimatedActiveHarnessesMB) / total
        let peak = Double(assessment.estimatedPeakTotalMB) / total
        let limit = Double(assessment.vmMemoryLimitMB) / total
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { g in
                let w = g.size.width
                ZStack(alignment: .leading) {
                    Rectangle().fill(theme.element)
                    Rectangle().fill(theme.warning.opacity(0.35)).frame(width: w * min(1, peak))
                    HStack(spacing: 0) {
                        Rectangle().fill(theme.muted).frame(width: w * base)
                        Rectangle().fill(theme.primary).frame(width: w * active)
                    }
                    Rectangle().fill(theme.error).frame(width: 2).offset(x: w * limit - 1)
                }
            }
            .frame(height: 10)
            HStack(spacing: 12) {
                legend(theme.muted, "OS \(assessment.estimatedBaseOSMB)")
                legend(theme.primary, theme.tr("活跃 \(assessment.estimatedActiveHarnessesMB)", "Active \(assessment.estimatedActiveHarnessesMB)"))
                legend(theme.warning.opacity(0.5), theme.tr("峰值", "Peak"))
                legend(theme.error, theme.tr("VM 上限", "VM Limit"))
            }
            .font(theme.mono(0.7))
        }
    }

    private func legend(_ c: Color, _ t: String) -> some View {
        HStack(spacing: 4) { Rectangle().fill(c).frame(width: 8, height: 8); Text(t).foregroundStyle(theme.muted) }
    }
}

struct HandoffSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let sessionID: String

    @State private var target: AgentProviderKind = .claudeCode
    @State private var modelID = ""
    @State private var note = ""
    @State private var working = false
    @State private var didInit = false

    var body: some View {
        let session = model.sessions.first { $0.id == sessionID }
        NavigationStack {
            Form {
                if let session {
                    Section {
                        HStack(spacing: 8) {
                            Chip(text: session.activeProvider.shortName, icon: session.activeProvider.symbol, color: session.activeProvider.tint(theme))
                            Image(systemName: "arrow.right").foregroundStyle(theme.muted)
                            Chip(text: target.shortName, icon: target.symbol, color: target.tint(theme))
                        }
                        .themedRow(theme)
                    } footer: {
                        Text(theme.tr(
                            "同一会话 · 同一 worktree（\(session.gitBranch)）。将生成 .mobilecode-handoff.md 上下文包（diff 摘要 + 近期对话）并启动目标引擎。",
                            "Same session & worktree (\(session.gitBranch)). Generates .mobilecode-handoff.md (diff summary + recent messages) and launches the target agent."
                        ))
                    }
                }
                Section(theme.tr("目标", "Target Agent")) {
                    ForEach(AgentProviderKind.allCases.filter { $0 != session?.activeProvider }, id: \.self) { p in
                        ProviderOption(provider: p, selected: p == target)
                            .onTapGesture { target = p; modelID = "" }
                            .themedRow(theme)
                    }
                }
                if target.supportsModelFlag {
                    ModelEffortSection(provider: target, modelID: $modelID, effort: .constant(""), showsEffort: false)
                }
                Section(theme.tr("备注（写入上下文包）", "Handoff Note")) {
                    TextField(theme.tr("例如：codex 额度用尽，继续完成构建验证", "e.g. Continuing build verification on another model"), text: $note, axis: .vertical)
                        .lineLimit(2...5)
                        .themedRow(theme)
                }
            }
            .themedForm(theme)
            .navigationTitle(theme.tr("移交会话", "Handoff Session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(theme.tr("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(working ? theme.tr("移交中…", "Handing off…") : theme.tr("移交", "Handoff")) {
                        working = true
                        Task {
                            await model.handoff(sessionID: sessionID, to: target, model: modelID.isEmpty ? nil : modelID,
                                                note: note.isEmpty ? nil : note)
                            dismiss()
                        }
                    }
                    .disabled(working)
                }
            }
            .onAppear {
                guard !didInit else { return }
                didInit = true
                if let s = session, target == s.activeProvider {
                    target = AgentProviderKind.allCases.first { $0 != s.activeProvider } ?? .claudeCode
                }
                modelID = ""
            }
        }
        .presentationDetents([.large])
    }
}

// MARK: - Model / reasoning effort

struct RuntimeModeSection: View {
    @Environment(\.theme) private var theme
    @Binding var runtimeMode: AgentRuntimeMode
    var headerTitle: String? = nil

    var body: some View {
        Section {
            ForEach(AgentRuntimeMode.allCases) { mode in
                Button {
                    runtimeMode = mode
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: mode.symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(mode.tint(theme))
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.label)
                                .font(theme.mono(0.88, weight: .semibold))
                                .foregroundStyle(theme.text)
                            Text(mode.summary)
                                .font(theme.mono(0.72))
                                .foregroundStyle(theme.muted)
                        }
                        Spacer()
                        Image(systemName: mode == runtimeMode ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(mode == runtimeMode ? theme.primary : theme.border)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .themedRow(theme)
            }
        } header: {
            Text(headerTitle ?? theme.tr("权限模式", "Permissions"))
        } footer: {
            Text(theme.tr(
                "参考 t3code 权限体系：可随时在聊天输入框底部切换，实时作用于下一次工具调用，无需重启 Agent。",
                "t3code-style live permissions: switch anytime from the composer bar without restarting the agent."
            ))
        }
    }
}

/// Model text field with searchable full-list picker + reasoning-effort picker. Empty strings mean "CLI default".
struct ModelEffortSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let provider: AgentProviderKind
    @Binding var modelID: String
    @Binding var effort: String
    var extraModels: [ACPSelectChoice] = []
    var extraEfforts: [ACPSelectChoice] = []
    var showsEffort = true

    private var relayChoices: [ACPSelectChoice] {
        model.relayModels(for: provider)
    }

    private var isRelayActive: Bool {
        model.harness(provider).isRelayActive
    }

    private var allSuggestions: [ACPSelectChoice] {
        Self.mergedModels(provider: provider, extraModels: extraModels, relayChoices: relayChoices)
    }

    static func mergedModels(
        provider: AgentProviderKind,
        extraModels: [ACPSelectChoice],
        relayChoices: [ACPSelectChoice]
    ) -> [ACPSelectChoice] {
        var list: [ACPSelectChoice] = []
        var seenValues = Set<String>()
        var seenNames = Set<String>()
        func append(_ choice: ACPSelectChoice) {
            if !seenValues.contains(choice.value) && !seenNames.contains(choice.name) {
                seenValues.insert(choice.value)
                seenNames.insert(choice.name)
                list.append(choice)
            }
        }
        for m in extraModels { append(m) }
        for m in relayChoices { append(m) }
        for s in provider.suggestedModels { append(ACPSelectChoice(value: s, name: s)) }
        return list
    }

    private var allEfforts: [ACPSelectChoice] {
        if !extraEfforts.isEmpty {
            return extraEfforts.filter { !$0.value.isEmpty }
        }
        return provider.supportedEfforts.map { ACPSelectChoice(value: $0, name: $0.effortLabel) }
    }

    var body: some View {
        if provider.supportsModelFlag || !extraModels.isEmpty || !relayChoices.isEmpty || (showsEffort && !allEfforts.isEmpty) {
            Section {
                if provider.supportsModelFlag || !extraModels.isEmpty || !relayChoices.isEmpty {
                    TextField(theme.tr("模型（留空 = Agent 默认）", "Model (blank = agent default)"), text: $modelID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .themedRow(theme)

                    NavigationLink {
                        SearchableModelPickerView(
                            provider: provider,
                            extraModels: extraModels,
                            selectedValue: $modelID
                        )
                    } label: {
                        HStack {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(theme.primary)
                            Text(isRelayActive && !relayChoices.isEmpty
                                 ? theme.tr("选择中转站模型", "Select Relay Model")
                                 : theme.tr("从模型列表选择", "Browse Models"))
                            Spacer()
                            Text(theme.tr("共 \(allSuggestions.count) 个", "\(allSuggestions.count)"))
                                .font(theme.mono(0.78))
                                .foregroundStyle(theme.muted)
                        }
                    }
                    .themedRow(theme)
                }
                if showsEffort, !allEfforts.isEmpty {
                    Picker(theme.tr("思考强度", "Reasoning Effort"), selection: $effort) {
                        Text(theme.tr("默认", "Default")).tag("")
                        ForEach(allEfforts) { e in Text(e.name).tag(e.value) }
                    }
                    .themedRow(theme)
                }
            } header: {
                Text(theme.tr("模型", "Model"))
            } footer: {
                Text(provider.modelFooter)
            }
            .task(id: provider) {
                // Auto-fetch relay models once if relay is active and model list hasn't been populated yet.
                if isRelayActive && relayChoices.isEmpty && !model.isDemo {
                    _ = await model.refreshHarnessRelayModels(provider, silent: true)
                }
            }
        }
    }
}

/// Full searchable model picker pushed inside the existing `NavigationStack` (immune to Form/Sheet dismissal bugs).
struct SearchableModelPickerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    let provider: AgentProviderKind
    var extraModels: [ACPSelectChoice] = []
    @Binding var selectedValue: String
    /// When true (used in Harness Relay config), keeps raw model IDs without `mobilecode-relay/` prefix.
    var preferRawIDs: Bool = false

    @State private var query = ""
    @State private var refreshing = false

    private var isRelayActive: Bool {
        model.harness(provider).isRelayActive
    }

    private var allModels: [ACPSelectChoice] {
        let relayChoices: [ACPSelectChoice]
        if preferRawIDs {
            let raw = model.harness(provider).relay?.discoveredModels ?? []
            relayChoices = raw.map { ACPSelectChoice(value: $0, name: $0) }
        } else {
            relayChoices = model.relayModels(for: provider)
        }
        return ModelEffortSection.mergedModels(
            provider: provider,
            extraModels: extraModels,
            relayChoices: relayChoices
        )
    }

    private var filtered: [ACPSelectChoice] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return allModels }
        return allModels.filter {
            $0.name.lowercased().contains(q) || $0.value.lowercased().contains(q)
        }
    }

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    selectedValue = ""
                    dismiss()
                } label: {
                    HStack {
                        Text(theme.tr("默认（由 Agent 决定）", "Default (Agent chooses)"))
                            .font(theme.mono(0.88))
                            .foregroundStyle(theme.text)
                        Spacer()
                        if selectedValue.isEmpty {
                            Image(systemName: "checkmark").foregroundStyle(theme.primary)
                        }
                    }
                }
                .themedRow(theme)
            }

            ForEach(filtered) { item in
                Button {
                    selectedValue = item.value
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(theme.mono(0.86))
                                .foregroundStyle(theme.text)
                            if item.value != item.name {
                                Text(item.value)
                                    .font(theme.mono(0.7))
                                    .foregroundStyle(theme.muted)
                            }
                        }
                        Spacer()
                        if selectedValue == item.value {
                            Image(systemName: "checkmark").foregroundStyle(theme.primary)
                        }
                    }
                }
                .themedRow(theme)
            }
        }
        .themedForm(theme)
        .searchable(text: $query, prompt: theme.tr("搜索模型 ID…", "Search model IDs…"))
        .navigationTitle(theme.tr("选择模型（\(allModels.count)）", "Models (\(allModels.count))"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isRelayActive {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        refreshing = true
                        Task {
                            _ = await model.refreshHarnessRelayModels(provider)
                            refreshing = false
                        }
                    } label: {
                        if refreshing { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                    }
                    .disabled(refreshing || model.isDemo)
                }
            }
        }
    }
}

/// Change model / effort / permissions of an existing session (live via ACP when supported, else restarts the process).
struct SessionModelSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let sessionID: String
    @State private var modelID = ""
    @State private var effort = ""
    @State private var runtimeMode: AgentRuntimeMode = .approvalRequired
    @State private var working = false
    @State private var didInit = false

    var body: some View {
        let session = model.sessions.first { $0.id == sessionID }
        let liveModels = model.acpModels[sessionID] ?? []
        let liveEfforts = model.acpEfforts[sessionID] ?? []
        NavigationStack {
            Form {
                if let session {
                    ModelEffortSection(
                        provider: session.activeProvider,
                        modelID: $modelID,
                        effort: $effort,
                        extraModels: liveModels,
                        extraEfforts: liveEfforts
                    )
                    if session.activeProvider != .interactiveShell {
                        RuntimeModeSection(runtimeMode: $runtimeMode)
                    }
                    if session.activeProvider.requiresGuestHarnessProcess {
                        Section {
                            Text(session.activeProvider.usesACP
                                 ? theme.tr("支持实时切换的 ACP Agent 会直接通过 session/set_config_option 切换模型/强度（保留上下文）；权限模式始终实时生效。",
                                            "ACP agents switch model & effort live via session/set_config_option (preserving context); permission changes always apply live.")
                                 : theme.tr("修改模型会重启 \(session.activeProvider.shortName) 进程（worktree 文件不受影响，CLI 内存上下文会丢失）。",
                                            "Changing model restarts \(session.activeProvider.shortName) (worktree files stay intact; in-memory CLI context resets)."))
                                .font(theme.mono(0.78)).foregroundStyle(theme.muted)
                                .themedRow(theme)
                        }
                    }
                } else {
                    Text(theme.tr("会话不存在", "Session not found")).themedRow(theme)
                }
            }
            .themedForm(theme)
            .navigationTitle(theme.tr("模型与权限", "Model & Permissions"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(theme.tr("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(working ? theme.tr("应用中…", "Applying…") : theme.tr("应用", "Apply")) {
                        working = true
                        Task {
                            if let session {
                                let modelChanged = (session.activeModelID ?? "") != modelID || (session.reasoningEffort ?? "") != effort
                                let modeChanged = model.effectiveRuntimeMode(for: session) != runtimeMode
                                if modeChanged {
                                    await model.updateSessionRuntimeMode(sessionID: sessionID, mode: runtimeMode)
                                }
                                if modelChanged {
                                    await model.updateModelSettings(sessionID: sessionID, modelID: modelID, effort: effort)
                                }
                            }
                            dismiss()
                        }
                    }
                    .disabled(working || session == nil)
                }
            }
            .onAppear {
                guard !didInit else { return }
                didInit = true
                modelID = session?.activeModelID ?? ""
                effort = session?.reasoningEffort ?? ""
                runtimeMode = model.effectiveRuntimeMode(for: session)
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Command palette (opencode ctrl+p)

struct CommandPalette: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeManager.self) private var themes
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool

    private struct Entry: Identifiable {
        let id: String
        let group: String
        let title: String
        let hint: String
        let run: () -> Void
    }

    private var entries: [Entry] {
        var list: [Entry] = SlashCommand.all.map { cmd in
            Entry(id: "cmd-\(cmd.id)", group: "commands", title: "/" + cmd.id, hint: cmd.summary) {
                dismiss()
                Task { try? await Task.sleep(for: .milliseconds(300)); cmd.run(model, workspace) }
            }
        }
        list += model.sessions.map { s in
            Entry(id: "s-\(s.id)", group: "sessions", title: s.title, hint: s.activeProvider.shortName) {
                model.select(s.id); dismiss()
            }
        }
        list += themes.allSkins.map { skin in
            Entry(id: "t-\(skin.id)", group: "themes", title: "theme: " + skin.name, hint: skin.id == themes.selectedSkinID ? "current" : "") {
                themes.selectedSkinID = skin.id
            }
        }
        list += AppearanceMode.allCases.map { m in
            Entry(id: "a-\(m.rawValue)", group: "themes", title: "appearance: " + m.label, hint: m == themes.appearance ? "current" : "") {
                themes.appearance = m
            }
        }
        list += model.media.items.map { item in
            Entry(id: "m-\(item.id)", group: "media", title: item.title, hint: item.kindLabel) {
                dismiss()
                Task { try? await Task.sleep(for: .milliseconds(300)); model.media.open(item) }
            }
        }
        guard !query.isEmpty else { return list }
        let q = query.lowercased()
        return list.filter { $0.title.lowercased().contains(q) || $0.hint.lowercased().contains(q) || $0.group.contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(">").font(theme.mono(1.1, weight: .bold)).foregroundStyle(theme.primary)
                TextField("", text: $query, prompt: Text(theme.tr("搜索命令、会话、皮肤…", "Search commands, sessions, skins…")).foregroundStyle(theme.muted))
                    .font(theme.mono(1))
                    .foregroundStyle(theme.text)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { entries.first?.run() }
                KeyHint(key: "esc", label: "close")
            }
            .padding(16)
            HRule()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let grouped = Dictionary(grouping: entries, by: \.group)
                    ForEach(["commands", "sessions", "media", "themes"], id: \.self) { g in
                        if let items = grouped[g], !items.isEmpty {
                            RuleHeader(title: g).padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 4)
                            ForEach(items) { e in
                                Button(action: e.run) {
                                    HStack {
                                        Text(e.title).foregroundStyle(theme.text).lineLimit(1)
                                        Spacer()
                                        Text(e.hint).foregroundStyle(e.hint == "current" ? theme.primary : theme.muted).lineLimit(1)
                                    }
                                    .font(theme.mono(0.9))
                                    .padding(.horizontal, 16).padding(.vertical, 9)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                            }
                        }
                    }
                }
                .padding(.bottom, 20)
            }
        }
        .onAppear { focused = true }
        .presentationDetents([.medium, .large])
    }
}
