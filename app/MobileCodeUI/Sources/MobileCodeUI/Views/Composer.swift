import SwiftUI
import MobileCodeCore

@MainActor
struct SlashCommand: Identifiable {
    let id: String
    let summary: String
    let run: @MainActor (AppModel, WorkspaceActions) -> Void

    static var all: [SlashCommand] {
        [
            SlashCommand(id: "new", summary: L10n.tr("新建会话", "New session")) { _, w in w.route(.newSession) },
            SlashCommand(id: "permissions", summary: L10n.tr("调整当前会话权限 / 模型", "Adjust session permissions & model")) { m, w in
                if let s = m.selectedSessionID { w.route(.modelSettings(s)) } else { w.route(.settings) }
            },
            SlashCommand(id: "handoff", summary: L10n.tr("移交给其他模型", "Handoff to another agent")) { m, w in if let s = m.selectedSessionID { w.route(.handoff(s)) } },
            SlashCommand(id: "diff", summary: L10n.tr("查看工作区 Diff", "View workspace diff")) { m, _ in
                if let s = m.selectedSessionID { Task { await m.refreshDiff(sessionID: s, autoPresent: true) } }
            },
            SlashCommand(id: "terminal", summary: L10n.tr("打开终端", "Open terminal")) { m, _ in
                if let s = m.selectedSession { m.publishTerminal(for: s, autoPresent: false) }
                if let t = m.media.items.first(where: { $0.kind == .terminal }) { m.media.open(t) }
            },
            SlashCommand(id: "preview", summary: L10n.tr("打开 dev server 预览", "Open dev server preview")) { m, _ in
                if let r = m.portRules.first { m.openPreview(r) } else { m.show(.info, L10n.tr("没有检测到 dev server 端口", "No active dev server ports detected")) }
            },
            SlashCommand(id: "theme", summary: L10n.tr("切换 / 自定义皮肤", "Switch or customize skin")) { _, w in w.route(.skins) },
            SlashCommand(id: "settings", summary: L10n.tr("设置", "Settings")) { _, w in w.route(.settings) },
            SlashCommand(id: "sessions", summary: L10n.tr("会话列表", "Toggle sessions sidebar")) { _, w in w.toggleSidebar() },
        ]
    }
}

struct Composer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace
    @State private var text = ""
    @State private var editingQueueID: UUID?
    @FocusState private var focused: Bool

    private var slashMatches: [SlashCommand] {
        guard editingQueueID == nil, text.hasPrefix("/"), !text.contains(" ") else { return [] }
        let q = text.dropFirst().lowercased()
        return SlashCommand.all.filter { q.isEmpty || $0.id.hasPrefix(q) }
    }

    var body: some View {
        let session = model.selectedSession
        let busy = session.map { model.busySessions.contains($0.id) } ?? false
        let queued = session.map { model.queuedPrompts(for: $0.id) } ?? []
        VStack(alignment: .leading, spacing: 0) {
            if !slashMatches.isEmpty { slashList }
            if let s = session, !queued.isEmpty {
                queueTray(session: s, items: queued)
            }
            if editingQueueID != nil {
                editingBanner
            }
            HRule()
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    Text(editingQueueID != nil ? "✎" : "›")
                        .font(theme.mono(1.15, weight: .bold))
                        .foregroundStyle(editingQueueID != nil ? theme.warning : (focused ? theme.primary : theme.muted))
                    TextField("", text: $text, prompt: Text(placeholder(session, busy: busy)).foregroundStyle(theme.muted), axis: .vertical)
                        .font(theme.mono(0.95))
                        .foregroundStyle(theme.text)
                        .lineLimit(1...8)
                        .focused($focused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(submit)
                        .submitLabel(.send)
                    if busy && editingQueueID == nil && session?.activeProvider != .nativeAPI {
                        if canSend && !text.hasPrefix("/"), let sid = session?.id {
                            Button {
                                let urgent = text
                                text = ""
                                model.insertPromptImmediately(urgent, in: sid)
                            } label: {
                                Image(systemName: "bolt.fill").font(.system(size: 12, weight: .bold))
                                    .frame(width: 30, height: 30)
                                    .background(theme.element, in: RoundedRectangle(cornerRadius: theme.radius))
                                    .foregroundStyle(theme.warning)
                            }
                            .accessibilityLabel(theme.tr("立即插入", "Insert Now"))
                            .help(theme.tr("中断当前回合，立即执行此提示词", "Interrupt current turn and run immediately"))
                        }
                        Button { model.interrupt() } label: {
                            Image(systemName: "stop.fill").font(.system(size: 12))
                                .frame(width: 30, height: 30)
                                .background(theme.element, in: RoundedRectangle(cornerRadius: theme.radius))
                                .foregroundStyle(theme.error)
                        }
                        .accessibilityLabel(theme.tr("中断", "Interrupt"))
                    }
                    Button(action: submit) {
                        Image(systemName: sendButtonIcon(busy: busy)).font(.system(size: 13, weight: .bold))
                            .frame(width: 30, height: 30)
                            .background(canSend ? (editingQueueID != nil ? theme.warning : theme.primary) : theme.element,
                                        in: RoundedRectangle(cornerRadius: theme.radius))
                            .foregroundStyle(canSend ? theme.onPrimary : theme.muted)
                    }
                    .disabled(!canSend)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel(editingQueueID != nil ? theme.tr("保存修改", "Save Edit") : (busy ? theme.tr("加入队列", "Enqueue") : theme.tr("发送", "Send")))
                }
                HStack(spacing: 8) {
                    if let s = session {
                        Menu {
                            if s.activeProvider.supportsModelFlag || !s.activeProvider.supportedEfforts.isEmpty {
                                Button { workspace.route(.modelSettings(s.id)) } label: {
                                    Label(theme.tr("模型与权限", "Model & Permissions"), systemImage: "slider.horizontal.3")
                                }
                            }
                            Button { workspace.route(.handoff(s.id)) } label: {
                                Label(theme.tr("移交给其他 agent", "Handoff to another agent"), systemImage: "arrow.left.arrow.right")
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(s.activeProvider.shortName).foregroundStyle(s.activeProvider.tint(theme)).fontWeight(.semibold)
                                Text(s.modelSummary).foregroundStyle(theme.muted).lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8)).foregroundStyle(theme.muted)
                            }
                            .font(theme.mono(0.78))
                        }
                        if s.activeProvider != .interactiveShell {
                            let activeMode = model.effectiveRuntimeMode(for: s)
                            Menu {
                                Section(theme.tr("权限模式（实时生效）", "Permissions (Live)")) {
                                    ForEach(AgentRuntimeMode.allCases) { mode in
                                        Button {
                                            Task { await model.updateSessionRuntimeMode(sessionID: s.id, mode: mode) }
                                        } label: {
                                            Label {
                                                VStack(alignment: .leading) {
                                                    Text(mode.label)
                                                    Text(mode.summary)
                                                }
                                            } icon: {
                                                Image(systemName: mode == activeMode ? "checkmark" : mode.symbol)
                                            }
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: activeMode.symbol).font(.system(size: 10))
                                    Text(activeMode.shortLabel).lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 8)).foregroundStyle(theme.muted)
                                }
                                .font(theme.mono(0.74, weight: activeMode == .fullAccess ? .semibold : .regular))
                                .foregroundStyle(activeMode == model.defaultRuntimeMode && activeMode != .fullAccess ? theme.muted : activeMode.tint(theme))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(theme.element, in: RoundedRectangle(cornerRadius: theme.radius))
                                .overlay(
                                    RoundedRectangle(cornerRadius: theme.radius)
                                        .strokeBorder(activeMode == .fullAccess ? activeMode.tint(theme).opacity(0.6) : theme.border, lineWidth: 1)
                                )
                            }
                            .accessibilityLabel(theme.tr("权限：\(activeMode.shortLabel)", "Permissions: \(activeMode.shortLabel)"))
                        }
                    }
                    Spacer()
                    if workspace.layout == .wide {
                        KeyHint(key: "⌘⏎", label: busy ? "queue" : "send")
                        KeyHint(key: "/", label: "commands")
                    } else {
                        KeyHint(key: "/", label: "cmd")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(theme.bg.opacity(0.95))
        }
        .onChange(of: model.selectedSessionID) { _, _ in
            editingQueueID = nil
        }
    }

    private func sendButtonIcon(busy: Bool) -> String {
        if editingQueueID != nil { return "checkmark" }
        if busy && model.selectedSession?.activeProvider != .interactiveShell && !text.hasPrefix("/") {
            return "text.badge.plus"
        }
        return "arrow.up"
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (model.selectedSession != nil || text.hasPrefix("/"))
    }

    private func placeholder(_ s: AgentSession?, busy: Bool) -> String {
        if editingQueueID != nil { return theme.tr("修改队列中的提示词…", "Edit queued prompt…") }
        guard let s else { return theme.tr("输入 / 查看命令", "Type / for commands") }
        if s.activeProvider == .interactiveShell { return theme.tr("输入 shell 命令…", "Enter shell command…") }
        if busy { return theme.tr("当前正在执行，发送将加入队列（⚡ 可立即插入）…", "Turn running — send to queue (⚡ to insert now)…") }
        return theme.tr("让 \(s.activeProvider.shortName) 做点什么…", "Ask \(s.activeProvider.shortName) to do something…")
    }

    private var editingBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil").font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.warning)
            Text(theme.tr("正在修改队列提示词", "Editing queued prompt")).font(theme.mono(0.76, weight: .semibold)).foregroundStyle(theme.warning)
            Spacer()
            Button(theme.tr("取消", "Cancel")) {
                editingQueueID = nil
                text = ""
            }
            .font(theme.mono(0.76))
            .foregroundStyle(theme.muted)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(theme.panel)
    }

    private func queueTray(session: AgentSession, items: [QueuedPrompt]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 11)).foregroundStyle(theme.primary)
                Text(theme.tr("待发送队列 · \(items.count) 条", "Queued · \(items.count)"))
                    .font(theme.mono(0.75, weight: .semibold))
                    .foregroundStyle(theme.primary)
                Spacer()
                Text(theme.tr("当前回合结束后自动依次发送", "Sends automatically after current turn"))
                    .font(theme.mono(0.7))
                    .foregroundStyle(theme.muted)
            }
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let isEditing = (editingQueueID == item.id)
                HStack(alignment: .center, spacing: 8) {
                    Text("#\(index + 1)")
                        .font(theme.mono(0.72, weight: .bold))
                        .foregroundStyle(isEditing ? theme.warning : theme.muted)
                        .frame(width: 22, alignment: .leading)
                    Text(item.text)
                        .font(theme.mono(0.8))
                        .foregroundStyle(theme.text)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        Button {
                            if editingQueueID == item.id {
                                editingQueueID = nil
                                text = ""
                            }
                            model.insertQueuedPromptNow(id: item.id, in: session.id)
                        } label: {
                            Label(theme.tr("插入", "Insert"), systemImage: "bolt.fill")
                                .labelStyle(.iconOnly)
                                .font(.system(size: 11, weight: .bold))
                                .frame(width: 26, height: 24)
                                .background(theme.element, in: RoundedRectangle(cornerRadius: theme.radius))
                                .foregroundStyle(theme.warning)
                        }
                        .accessibilityLabel(theme.tr("立即插入", "Insert Now"))
                        .help(theme.tr("中断当前回合，立即执行", "Interrupt current turn and run immediately"))

                        Button {
                            editingQueueID = item.id
                            text = item.text
                            focused = true
                        } label: {
                            Label(theme.tr("修改", "Edit"), systemImage: "pencil")
                                .labelStyle(.iconOnly)
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 26, height: 24)
                                .background(isEditing ? theme.warning.opacity(0.2) : theme.element,
                                            in: RoundedRectangle(cornerRadius: theme.radius))
                                .foregroundStyle(isEditing ? theme.warning : theme.text)
                        }
                        .accessibilityLabel(theme.tr("修改", "Edit"))
                        .help(theme.tr("修改该条队列消息", "Edit this queued prompt"))

                        Button {
                            if editingQueueID == item.id {
                                editingQueueID = nil
                                text = ""
                            }
                            model.withdrawQueuedPrompt(id: item.id, in: session.id)
                        } label: {
                            Label(theme.tr("撤回", "Withdraw"), systemImage: "arrow.uturn.backward")
                                .labelStyle(.iconOnly)
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 26, height: 24)
                                .background(theme.element, in: RoundedRectangle(cornerRadius: theme.radius))
                                .foregroundStyle(theme.error)
                        }
                        .accessibilityLabel(theme.tr("撤回", "Withdraw"))
                        .help(theme.tr("从发送队列撤回", "Withdraw from send queue"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(theme.bg.opacity(0.65), in: RoundedRectangle(cornerRadius: theme.radius))
                .overlay(
                    RoundedRectangle(cornerRadius: theme.radius)
                        .strokeBorder(isEditing ? theme.warning : theme.borderSubtle, lineWidth: 1)
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.panel)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var slashList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(slashMatches) { cmd in
                Button { run(cmd) } label: {
                    HStack {
                        Text("/" + cmd.id).foregroundStyle(theme.primary).frame(width: 110, alignment: .leading)
                        Text(cmd.summary).foregroundStyle(theme.muted)
                        Spacer()
                    }
                    .font(theme.mono(0.88))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
            }
        }
        .background(theme.panel)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func run(_ cmd: SlashCommand) {
        text = ""
        cmd.run(model, workspace)
    }

    private func submit() {
        if let editID = editingQueueID, let sid = model.selectedSessionID {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                model.withdrawQueuedPrompt(id: editID, in: sid)
            } else {
                model.updateQueuedPrompt(id: editID, text: trimmed, in: sid)
            }
            editingQueueID = nil
            text = ""
            return
        }
        if let first = slashMatches.first, text.hasPrefix("/") {
            run(SlashCommand.all.first { "/" + $0.id == text.lowercased() } ?? first)
            return
        }
        guard canSend else { return }
        model.send(text)
        text = ""
    }
}
