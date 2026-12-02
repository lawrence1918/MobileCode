import SwiftUI
import MobileCodeCore

struct ChatColumn: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace

    var body: some View {
        VStack(spacing: 0) {
            ChatHeader()
            HRule()
            Group {
                if let session = model.selectedSession {
                    TranscriptView(session: session)
                } else {
                    HomeView()
                }
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if workspace.layout == .compact { MediaCardDock() }
            }
            Composer()
            StatusFooter()
        }
    }
}

// MARK: - Header

struct ChatHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace

    var body: some View {
        HStack(spacing: 10) {
            IconButton(system: "sidebar.left", label: theme.tr("会话列表", "Sessions")) { workspace.toggleSidebar() }
            if let s = model.selectedSession {
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.title)
                        .font(theme.mono(1.0, weight: .semibold))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        StatusDot(color: s.runtimeState.tint(theme), pulsing: model.busySessions.contains(s.id))
                        Text(s.gitBranch).lineLimit(1)
                        if workspace.layout == .wide {
                            Text("·")
                            Text(s.guestWorktreePath).lineLimit(1).truncationMode(.head)
                        }
                    }
                    .font(theme.mono(0.72))
                    .foregroundStyle(theme.muted)
                }
            } else {
                Text("mobilecode").font(theme.mono(1.0, weight: .semibold)).foregroundStyle(theme.text)
            }
            Spacer(minLength: 4)
            if let s = model.selectedSession {
                IconButton(system: "plusminus", label: theme.tr("查看 Diff", "View Diff")) {
                    Task { await model.refreshDiff(sessionID: s.id, autoPresent: true) }
                }
            }
            mediaButton
            IconButton(system: "command", label: theme.tr("命令面板", "Command Palette")) { workspace.route(.palette) }
            if workspace.layout == .wide {
                IconButton(system: "gearshape", label: theme.tr("设置", "Settings")) { workspace.route(.settings) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(theme.bg.opacity(0.92))
    }

    @ViewBuilder private var mediaButton: some View {
        let count = model.media.items.count
        if workspace.layout == .wide {
            IconButton(system: model.media.isPaneOpen ? "rectangle.righthalf.inset.filled" : "rectangle.split.2x1",
                       label: theme.tr("媒体面板", "Media Pane"), badge: model.media.isPaneOpen ? 0 : count) { model.media.togglePane() }
                .disabled(count == 0)
        } else {
            IconButton(system: "square.stack", label: theme.tr("媒体", "Media"), badge: count) { workspace.route(.mediaList) }
                .disabled(count == 0)
        }
    }
}

struct IconButton: View {
    @Environment(\.theme) private var theme
    let system: String
    let label: String
    var badge: Int = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.text.opacity(0.85))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text(verbatim: "\(badge)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.onPrimary)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(theme.primary, in: Capsule())
                            .offset(x: 2, y: 2)
                    }
                }
        }
        .accessibilityLabel(label)
        .hoverEffect(.highlight)
    }
}

// MARK: - Home (no session)

struct HomeView: View {
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer(minLength: 40)
                Wordmark(scale: workspace.layout == .wide ? 1.2 : 0.85)
                VStack(alignment: .leading, spacing: 10) {
                    hint("/new", theme.tr("新建会话（独立 git worktree）", "New session (isolated git worktree)")) { workspace.route(.newSession) }
                    hint("/theme", theme.tr("切换或自定义皮肤", "Switch or customize skins")) { workspace.route(.skins) }
                    hint("/settings", theme.tr("语言 · 并发 · 权限 · 数据盘 · 保活", "Language · Concurrency · Permissions · Data Disk")) { workspace.route(.settings) }
                    hint("⌘K", theme.tr("命令面板", "Command palette")) { workspace.route(.palette) }
                }
                .frame(maxWidth: 360, alignment: .leading)
                if model.isDemo {
                    Text(theme.tr("demo mode · 未打包 Debian 镜像，数据为演示", "demo mode · no Debian image bundled"))
                        .font(theme.mono(0.75)).foregroundStyle(theme.muted)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(24)
        }
    }

    private func hint(_ key: String, _ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(key).foregroundStyle(theme.primary).frame(width: 84, alignment: .leading)
                Text(text).foregroundStyle(theme.muted)
                Spacer()
            }
            .font(theme.mono(0.9))
        }
    }
}

// MARK: - Footer (opencode status line)

struct StatusFooter: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace

    var body: some View {
        HStack(spacing: 10) {
            if let s = model.selectedSession {
                Text(URL(fileURLWithPath: s.repositoryPath).lastPathComponent).foregroundStyle(theme.text)
                Text(":" + s.gitBranch.replacingOccurrences(of: "mobilecode/", with: "")).foregroundStyle(theme.muted).lineLimit(1)
            } else {
                Text("~/workspace").foregroundStyle(theme.muted)
            }
            Spacer(minLength: 6)
            if !model.approvals.isEmpty {
                Text(verbatim: "● \(model.approvals.count) pending").foregroundStyle(theme.warning)
            }
            if let mem = model.memory {
                let color: Color = mem.pressureLevel == .critical ? theme.error : (mem.pressureLevel == .elevated ? theme.warning : theme.muted)
                Text(verbatim: "vm \(mem.guestUsedMB)/\(mem.guestTotalMB)M").foregroundStyle(color)
            }
            if workspace.layout == .wide {
                Text(model.policy.shortLabel).foregroundStyle(theme.secondary)
                if model.keepAlive.isProtected { Text("◉ bg").foregroundStyle(theme.success) }
            }
        }
        .font(theme.mono(0.72))
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(theme.panel)
    }
}
