import SwiftUI
import MobileCodeCore

struct SessionSidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace
    var onPick: () -> Void = {}

    @State private var closing: AgentSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Wordmark(scale: 0.55)
                Spacer()
                Button { workspace.route(.newSession) } label: {
                    Image(systemName: "plus").font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .background(theme.element, in: RoundedRectangle(cornerRadius: theme.radius))
                }
                .foregroundStyle(theme.text)
                .accessibilityLabel(theme.tr("新建会话", "New Session"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            HRule()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    RuleHeader(title: "sessions").padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 6)
                    if model.sessions.isEmpty {
                        Text(theme.tr("还没有会话 · /new 创建", "No sessions yet · /new to create"))
                            .font(theme.mono(0.82)).foregroundStyle(theme.muted)
                            .padding(.horizontal, 14)
                    }
                    ForEach(model.sessions) { s in
                        SessionRow(session: s, selected: s.id == model.selectedSessionID,
                                   pendingApprovals: model.approvals(for: s.id).count,
                                   busy: model.busySessions.contains(s.id))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.select(s.id)
                                onPick()
                            }
                            .contextMenu {
                                Button { workspace.route(.modelSettings(s.id)) } label: { Label(theme.tr("模型与权限", "Model & Permissions"), systemImage: "slider.horizontal.3") }
                                Button { workspace.route(.handoff(s.id)) } label: { Label(theme.tr("移交给其他模型", "Handoff to Another Agent"), systemImage: "arrow.left.arrow.right") }
                                Button { Task { await model.refreshDiff(sessionID: s.id, autoPresent: true) } } label: { Label(theme.tr("查看 Diff", "View Diff"), systemImage: "plusminus") }
                                Divider()
                                Button(role: .destructive) { closing = s } label: { Label(theme.tr("关闭会话", "Close Session"), systemImage: "xmark") }
                            }
                    }

                    if !model.portRules.isEmpty {
                        RuleHeader(title: "ports").padding(.horizontal, 14).padding(.top, 18).padding(.bottom, 6)
                        ForEach(model.portRules) { rule in
                            Button { model.openPreview(rule); onPick() } label: {
                                HStack(spacing: 8) {
                                    StatusDot(color: theme.success)
                                    Text(verbatim: ":\(rule.guestPort)").foregroundStyle(theme.text)
                                    Text(verbatim: "→ \(rule.hostPort)").foregroundStyle(theme.muted)
                                    Spacer()
                                    Text(rule.purpose.rawValue).foregroundStyle(theme.muted)
                                }
                                .font(theme.mono(0.82))
                                .padding(.horizontal, 14).padding(.vertical, 6)
                            }
                        }
                    }
                }
            }

            HRule()
            footer
        }
        .background(theme.panel.opacity(0.6))
        .confirmationDialog(
            theme.tr("关闭会话「\(closing?.title ?? "")」？", "Close session \"\(closing?.title ?? "")\"?"),
            isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
            titleVisibility: .visible
        ) {
            Button(theme.tr("关闭并保留 worktree", "Close & Keep Worktree")) {
                if let s = closing { Task { await model.close(sessionID: s.id, removeWorktree: false) } }
            }
            Button(theme.tr("关闭并删除 worktree", "Close & Delete Worktree"), role: .destructive) {
                if let s = closing { Task { await model.close(sessionID: s.id, removeWorktree: true) } }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let mem = model.memory {
                MemoryMeter(used: mem.guestUsedMB, total: max(mem.guestTotalMB, 1), pressure: mem.pressureLevel,
                            label: "vm")
            }
            HStack(spacing: 14) {
                Button { workspace.route(.palette) } label: { KeyHint(key: "⌘K", label: "commands") }
                Button { workspace.route(.skins) } label: { KeyHint(key: "◐", label: "skins") }
                Spacer()
                Button { workspace.route(.settings) } label: {
                    Image(systemName: "gearshape").foregroundStyle(theme.muted)
                }
                .accessibilityLabel(theme.tr("设置", "Settings"))
            }
        }
        .padding(14)
    }
}

struct SessionRow: View {
    @Environment(\.theme) private var theme
    let session: AgentSession
    let selected: Bool
    let pendingApprovals: Int
    let busy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                StatusDot(color: session.runtimeState.tint(theme), pulsing: busy)
                Text(session.title)
                    .font(theme.mono(0.92, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? theme.text : theme.text.opacity(0.85))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if pendingApprovals > 0 {
                    Text(verbatim: "\(pendingApprovals)")
                        .font(theme.mono(0.72, weight: .bold))
                        .foregroundStyle(theme.onPrimary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(theme.warning, in: Capsule())
                }
            }
            HStack(spacing: 6) {
                Image(systemName: session.activeProvider.symbol).font(.system(size: 9, weight: .bold))
                Text(session.activeProvider.shortName)
                Text("·")
                Text(session.runtimeState.label)
                Spacer()
                Text(session.lastActiveAt, format: .relative(presentation: .named))
            }
            .font(theme.mono(0.72))
            .foregroundStyle(theme.muted)
            .padding(.leading, 15)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(selected ? theme.element : .clear)
        .leadingBar(selected ? theme.primary : .clear)
    }
}

struct MemoryMeter: View {
    @Environment(\.theme) private var theme
    let used: Int
    let total: Int
    let pressure: MemoryPressureLevel
    var label: String

    var body: some View {
        let ratio = min(1, Double(used) / Double(total))
        let color: Color = switch pressure {
        case .normal: ratio > 0.8 ? theme.warning : theme.success
        case .elevated: theme.warning
        case .critical: theme.error
        }
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).foregroundStyle(theme.muted)
                Spacer()
                Text(verbatim: "\(used)/\(total) MB").foregroundStyle(theme.text)
            }
            .font(theme.mono(0.75))
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Rectangle().fill(theme.element)
                    Rectangle().fill(color).frame(width: g.size.width * ratio)
                }
            }
            .frame(height: 4)
        }
    }
}
