import SwiftUI
import MobileCodeCore

/// One row in the merged timeline of a session.
private enum TimelineEntry: Identifiable {
    case message(CanonicalMessage)
    case handoff(ProviderHandoffRecord)
    case media(MediaItem)

    var id: String {
        switch self {
        case .message(let m): return "m-\(m.id)"
        case .handoff(let h): return "h-\(h.id)"
        case .media(let i): return "x-\(i.id)"
        }
    }

    var date: Date {
        switch self {
        case .message(let m): return m.createdAt
        case .handoff(let h): return h.timestamp
        case .media(let i): return i.createdAt
        }
    }
}

struct TranscriptView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace
    let session: AgentSession

    private var entries: [TimelineEntry] {
        var list: [TimelineEntry] = session.messages.map { .message($0) }
        list += session.handoffHistory.map { .handoff($0) }
        list += model.media.items.filter { $0.sessionID == session.id }.map { .media($0) }
        return list.sorted { $0.date < $1.date }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: theme.space(14)) {
                    SessionIntro(session: session)
                    if entries.isEmpty && model.pendingPrompts[session.id] == nil && !model.busySessions.contains(session.id) {
                        EmptySessionHint(session: session)
                    }
                    ForEach(entries) { entry in
                        switch entry {
                        case .message(let m): MessageRow(message: m)
                        case .handoff(let h): HandoffRow(record: h)
                        case .media(let item): InlineMediaRow(item: item)
                        }
                    }
                    if let pending = model.pendingPrompts[session.id] {
                        UserBubble(text: pending, provider: session.activeProvider, date: nil)
                    }
                    if let plan = model.activePlan[session.id], !plan.isEmpty {
                        PlanCard(entries: plan)
                    }
                    if let thought = model.streamingThought[session.id], !thought.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ThinkingStreamRow(text: thought, provider: session.activeProvider)
                    }
                    if let live = model.liveEvents[session.id], !live.isEmpty {
                        LiveEventsView(events: live)
                    }
                    if let stream = model.streamingText[session.id], !stream.isEmpty {
                        StreamingAssistantBlock(text: stream, provider: session.activeProvider, modelID: session.activeModelID)
                    } else if model.busySessions.contains(session.id) && (model.liveEvents[session.id]?.isEmpty ?? true) {
                        ThinkingRow(provider: session.activeProvider)
                    }
                    ForEach(model.approvals(for: session.id)) { a in
                        ApprovalCard(approval: a)
                    }
                    Color.clear.frame(height: workspace.layout == .compact && model.media.cardItem != nil ? 110 : 8)
                        .id("bottom")
                }
                .padding(.horizontal, theme.space(16))
                .padding(.vertical, theme.space(14))
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onChange(of: session.messages.count) { _, _ in scrollDown(proxy) }
            .onChange(of: model.approvals.count) { _, _ in scrollDown(proxy) }
            .onChange(of: model.liveEvents[session.id]?.count) { _, _ in scrollDown(proxy) }
            .onChange(of: model.pendingPrompts[session.id]) { _, _ in scrollDown(proxy) }
            .onChange(of: model.streamingText[session.id]?.count) { _, _ in scrollDown(proxy) }
        }
    }

    private func scrollDown(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
    }
}

private struct SessionIntro: View {
    @Environment(\.theme) private var theme
    let session: AgentSession
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "# \(session.title)").font(theme.mono(1.05, weight: .bold)).foregroundStyle(theme.text)
            HStack(spacing: 6) {
                Chip(text: session.activeProvider.shortName, icon: session.activeProvider.symbol, color: session.activeProvider.tint(theme))
                if session.activeProvider.usesACP { Chip(text: "ACP", icon: "bolt.horizontal.circle", color: theme.info) }
                if let model = session.activeModelID { Chip(text: model) }
                Chip(text: session.gitBranch, icon: "arrow.triangle.branch")
            }
        }
        .padding(.bottom, 6)
    }
}

private struct EmptySessionHint: View {
    @Environment(\.theme) private var theme
    let session: AgentSession
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: session.activeProvider.usesACP ? "bubble.left.and.text.bubble.right" : "terminal")
                .foregroundStyle(theme.primary)
            Text(session.activeProvider.usesACP
                 ? theme.tr("已通过 ACP 连接 \(session.activeProvider.shortName)，在下方输入需求，回答将直接展示在聊天窗口中。",
                            "Connected to \(session.activeProvider.shortName) via ACP. Enter a prompt below to stream replies directly here.")
                 : (session.activeProvider == .nativeAPI
                    ? theme.tr("Native API 就绪，直接输入问题即可开始。", "Native API ready. Type a prompt below to begin.")
                    : theme.tr("Debian Shell 已启动，可在终端面板交互或直接发送命令。", "Debian Shell started. Use the terminal pane or send a command below.")))
                .font(theme.mono(0.82))
                .foregroundStyle(theme.muted)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.panel.opacity(0.6), in: RoundedRectangle(cornerRadius: theme.radius))
    }
}

/// Live streaming assistant markdown block while ACP `agent_message_chunk` tokens arrive.
struct StreamingAssistantBlock: View {
    @Environment(\.theme) private var theme
    let text: String
    let provider: AgentProviderKind
    let modelID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MarkdownText(source: text)
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).tint(provider.tint(theme))
                Text(modelID ?? provider.shortName)
                Text("· streaming…")
            }
            .font(theme.mono(0.72))
            .foregroundStyle(theme.muted)
        }
        .padding(.leading, theme.space(4))
    }
}

/// Collapsible live reasoning / thought output from ACP `agent_thought_chunk`.
struct ThinkingStreamRow: View {
    @Environment(\.theme) private var theme
    let text: String
    let provider: AgentProviderKind
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain").font(.system(size: 10, weight: .semibold)).foregroundStyle(provider.tint(theme))
                    Text(theme.tr("思考中", "Thinking")).foregroundStyle(theme.muted)
                    if !expanded {
                        Text(text.replacingOccurrences(of: "\n", with: " "))
                            .foregroundStyle(theme.muted.opacity(0.75))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 9)).foregroundStyle(theme.muted)
                }
                .font(theme.mono(0.78))
            }
            .buttonStyle(.plain)
            if expanded {
                Text(text)
                    .font(theme.mono(0.78))
                    .foregroundStyle(theme.muted)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.leading, 18)
            }
        }
        .padding(8)
        .background(theme.panel.opacity(0.5), in: RoundedRectangle(cornerRadius: theme.radius))
    }
}

/// Live task plan card emitted by ACP `plan` / `plan_update`.
struct PlanCard: View {
    @Environment(\.theme) private var theme
    let entries: [ACPPlanEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("PLAN").font(theme.mono(0.7, weight: .bold)).foregroundStyle(theme.primary)
            ForEach(entries) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: icon(for: entry.status))
                        .font(.system(size: 10))
                        .foregroundStyle(color(for: entry.status))
                    Text(entry.content)
                        .font(theme.mono(0.8))
                        .foregroundStyle(entry.status == "completed" ? theme.muted : theme.text)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.panel.opacity(0.7), in: RoundedRectangle(cornerRadius: theme.radius))
    }

    private func icon(for status: String) -> String {
        switch status {
        case "completed": return "checkmark.circle.fill"
        case "in_progress", "inProgress": return "arrow.trianglehead.2.clockwise"
        case "cancelled": return "xmark.circle"
        default: return "circle"
        }
    }

    private func color(for status: String) -> Color {
        switch status {
        case "completed": return theme.success
        case "in_progress", "inProgress": return theme.primary
        case "cancelled": return theme.muted
        default: return theme.muted
        }
    }
}

// MARK: - Messages

struct MessageRow: View {
    @Environment(\.theme) private var theme
    let message: CanonicalMessage

    var body: some View {
        switch message.role {
        case .user:
            UserBubble(text: message.content, provider: message.provider, date: message.createdAt)
        case .assistant:
            AssistantBlock(message: message)
        case .tool:
            ToolLine(name: message.toolName ?? "tool", detail: message.content)
        case .system:
            Text(message.content)
                .font(theme.mono(0.8)).italic()
                .foregroundStyle(theme.muted)
        }
    }
}

struct UserBubble: View {
    @Environment(\.theme) private var theme
    let text: String
    let provider: AgentProviderKind
    let date: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(theme.mono(0.95))
                .foregroundStyle(theme.text)
                .lineSpacing(theme.lineSpacing)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                Text("you")
                if let date { Text("·"); Text(date, style: .time) } else { Text("· sending…") }
            }
            .font(theme.mono(0.72))
            .foregroundStyle(theme.muted)
        }
        .padding(.vertical, theme.space(10))
        .padding(.leading, theme.space(14) + theme.barWidth)
        .padding(.trailing, theme.space(12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: theme.radius))
        .leadingBar(theme.primary)
        .clipShape(RoundedRectangle(cornerRadius: theme.radius))
    }
}

struct AssistantBlock: View {
    @Environment(\.theme) private var theme
    let message: CanonicalMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MarkdownText(source: message.content)
            HStack(spacing: 6) {
                Image(systemName: message.provider.symbol).font(.system(size: 9, weight: .bold))
                    .foregroundStyle(message.provider.tint(theme))
                Text(message.modelID ?? message.provider.shortName)
                Text("·")
                Text(message.createdAt, style: .time)
            }
            .font(theme.mono(0.72))
            .foregroundStyle(theme.muted)
        }
        .padding(.leading, theme.space(4))
    }
}

/// Minimal markdown: fenced code blocks rendered as panels, everything else through `AttributedString` inline markdown.
struct MarkdownText: View {
    @Environment(\.theme) private var theme
    let source: String

    private struct Segment: Identifiable { let id: Int; let code: Bool; let lang: String; let text: String }

    private var segments: [Segment] {
        var out: [Segment] = []
        var code = false
        var lang = ""
        var buffer: [String] = []
        func flush() {
            let t = buffer.joined(separator: "\n")
            if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(Segment(id: out.count, code: code, lang: lang, text: t)) }
            buffer.removeAll()
        }
        for line in source.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                if !code { lang = String(line.trimmingCharacters(in: .whitespaces).dropFirst(3)) }
                code.toggle()
            } else {
                buffer.append(line)
            }
        }
        flush()
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(segments) { seg in
                if seg.code {
                    VStack(alignment: .leading, spacing: 4) {
                        if !seg.lang.isEmpty {
                            Text(seg.lang).font(theme.mono(0.7)).foregroundStyle(theme.muted)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(seg.text).font(theme.mono(0.85)).foregroundStyle(theme.text).textSelection(.enabled)
                        }
                    }
                    .tuiPanel(fill: theme.element, padding: 10)
                } else {
                    Text(attributed(seg.text))
                        .font(theme.prose(0.95))
                        .foregroundStyle(theme.text)
                        .lineSpacing(theme.lineSpacing)
                        .tint(theme.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func attributed(_ text: String) -> AttributedString {
        var a = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        for run in a.runs where run.inlinePresentationIntent?.contains(.code) == true {
            a[run.range].foregroundColor = theme.primary
            a[run.range].backgroundColor = theme.element
        }
        return a
    }
}

struct ToolLine: View {
    @Environment(\.theme) private var theme
    let name: String
    let detail: String
    var state: LiveEvent.State? = nil
    @State private var expanded = false

    private struct DisplayParts {
        let label: String
        let preview: String
        let fullBody: String
        let isExpandable: Bool
    }

    static func icon(for tool: String) -> String {
        let t = tool.lowercased()
        if t.contains("bash") || t.contains("shell") || t.contains("exec") || t.contains("command") || t.contains("terminal") { return "terminal" }
        if t.contains("read") || t.contains("view") { return "doc.text" }
        if t.contains("write") || t.contains("edit") || t.contains("patch") { return "pencil" }
        if t.contains("grep") || t.contains("search") || t.contains("glob") || t.contains("list") || t.contains("find") { return "magnifyingglass" }
        if t.contains("delete") || t.contains("remove") { return "trash" }
        if t.contains("fetch") || t.contains("web") || t.contains("http") { return "globe" }
        return "gearshape"
    }

    private static func looksLikeShell(_ text: String) -> Bool {
        if text.contains("&&") || text.contains("||") || text.contains(" | ") || text.contains(">/") || text.contains("2>&1") || text.contains("$(") || text.contains("; ") {
            return true
        }
        let firstLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces).lowercased()
        let prefixes = [
            "echo ", "stat ", "ls ", "cat ", "cd ", "git ", "python", "node ", "npm ", "pnpm ",
            "bash ", "sh ", "zsh ", "grep ", "rg ", "find ", "curl ", "wget ", "rm ", "cp ",
            "mv ", "mkdir ", "touch ", "chmod ", "env ", "export ", "set ", "swift ", "xcodebuild "
        ]
        return prefixes.contains { trimmed.hasPrefix($0) }
    }

    private static func inferShortLabel(from oversizedTitle: String) -> String {
        if looksLikeShell(oversizedTitle) { return "Shell" }
        let firstWord = oversizedTitle
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .first
            .map(String.init) ?? ""
        switch firstWord.lowercased() {
        case "read", "view": return "Read"
        case "write", "edit", "patch", "update": return "Edit"
        case "search", "grep", "find", "list": return "Search"
        case "delete", "remove": return "Delete"
        case "fetch", "web": return "Fetch"
        case "run", "exec", "execute", "bash", "shell": return "Shell"
        default:
            return oversizedTitle.contains("\n") ? "Shell" : "Tool"
        }
    }

    private var display: DisplayParts {
        let rawName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameHasNewline = rawName.contains("\n") || rawName.contains("\r")
        let nameIsOversized = nameHasNewline || rawName.count > 32 || (Self.looksLikeShell(rawName) && rawName.contains(" "))

        let label: String
        let fullBody: String
        if nameIsOversized {
            label = Self.inferShortLabel(from: rawName)
            if rawDetail.isEmpty {
                fullBody = rawName
            } else if rawDetail.hasPrefix(rawName) || rawDetail.contains(rawName) {
                fullBody = rawDetail
            } else if rawName.hasPrefix(rawDetail) {
                fullBody = rawName
            } else {
                fullBody = "\(rawName)\n\(rawDetail)"
            }
        } else {
            label = rawName.isEmpty ? "Tool" : rawName
            fullBody = (rawDetail == rawName) ? "" : rawDetail
        }

        let nonEmptyLines = fullBody
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let preview = nonEmptyLines.first ?? ""
        let isMultiLine = fullBody.contains("\n") || fullBody.contains("\r")
        let isExpandable = !fullBody.isEmpty && (isMultiLine || preview.count > 40)
        return DisplayParts(label: label, preview: preview, fullBody: fullBody, isExpandable: isExpandable)
    }

    var body: some View {
        let info = display
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if info.isExpandable {
                    withAnimation(.snappy) { expanded.toggle() }
                }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    statusGlyph(for: info.label)
                    Text(info.label)
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if !info.preview.isEmpty {
                        Text(info.preview)
                            .foregroundStyle(theme.muted)
                            .lineLimit(1)
                            .truncationMode(info.preview.hasPrefix("/") ? .middle : .tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if info.isExpandable {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9))
                            .foregroundStyle(theme.muted)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded && info.isExpandable {
                Text(info.fullBody)
                    .foregroundStyle(theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(theme.panel.opacity(0.6), in: RoundedRectangle(cornerRadius: theme.radius))
                    .padding(.leading, 22)
                    .textSelection(.enabled)
            }
        }
        .font(theme.mono(0.82))
        .padding(.leading, theme.space(4))
    }

    @ViewBuilder private func statusGlyph(for label: String) -> some View {
        switch state {
        case .running:
            ProgressView().controlSize(.mini).tint(theme.primary).frame(width: 14)
        case .denied:
            Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(theme.error).frame(width: 14)
        default:
            Image(systemName: Self.icon(for: label)).font(.system(size: 10, weight: .semibold)).foregroundStyle(theme.muted).frame(width: 14)
        }
    }
}

struct LiveEventsView: View {
    let events: [LiveEvent]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(events) { e in ToolLine(name: e.tool, detail: e.detail, state: e.state) }
        }
    }
}

struct ThinkingRow: View {
    @Environment(\.theme) private var theme
    let provider: AgentProviderKind
    @State private var phase = 0
    private let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.08)) { ctx in
            let i = Int(ctx.date.timeIntervalSinceReferenceDate / 0.08) % frames.count
            HStack(spacing: 8) {
                Text(frames[i]).foregroundStyle(provider.tint(theme))
                Text(verbatim: "\(provider.shortName) is working…").foregroundStyle(theme.muted)
            }
            .font(theme.mono(0.85))
        }
    }
}

struct HandoffRow: View {
    @Environment(\.theme) private var theme
    let record: ProviderHandoffRecord
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(theme.borderSubtle).frame(width: 16, height: 1)
            Image(systemName: "arrow.left.arrow.right").font(.system(size: 10, weight: .bold)).foregroundStyle(theme.secondary)
            Text("handoff").foregroundStyle(theme.secondary)
            Text(record.fromProvider.shortName).foregroundStyle(record.fromProvider.tint(theme))
            Text("→").foregroundStyle(theme.muted)
            Text(record.toProvider.shortName).foregroundStyle(record.toProvider.tint(theme))
            if let reason = record.reason { Text(verbatim: "· \(reason)").foregroundStyle(theme.muted).lineLimit(1) }
            Rectangle().fill(theme.borderSubtle).frame(height: 1)
        }
        .font(theme.mono(0.78))
        .padding(.vertical, 4)
    }
}

// MARK: - Approvals

struct ApprovalCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let approval: PendingApproval

    var body: some View {
        let tint = approval.riskLevel.tint(theme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield").foregroundStyle(tint)
                Text("permission required").foregroundStyle(theme.text).fontWeight(.semibold)
                Spacer()
                Text(approval.riskLevel.rawValue.uppercased())
                    .font(theme.mono(0.7, weight: .bold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: theme.radius).strokeBorder(tint, lineWidth: 1))
            }
            .font(theme.mono(0.85))

            VStack(alignment: .leading, spacing: 4) {
                Text(approval.actionType).font(theme.mono(0.72)).foregroundStyle(theme.muted)
                ScrollView(.horizontal, showsIndicators: false) {
                    Text("$ " + (approval.command ?? approval.filePath ?? "—"))
                        .font(theme.mono(0.9))
                        .foregroundStyle(theme.text)
                        .textSelection(.enabled)
                }
                if let cwd = approval.cwd {
                    Text(verbatim: "in \(cwd)").font(theme.mono(0.72)).foregroundStyle(theme.muted).lineLimit(1).truncationMode(.head)
                }
            }
            .tuiPanel(fill: theme.element, padding: 10)

            if !approval.riskReasons.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(approval.riskReasons, id: \.self) { r in
                        Text(verbatim: "· \(r)").font(theme.mono(0.78)).foregroundStyle(theme.muted)
                    }
                }
            }

            HStack(spacing: 8) {
                Button(theme.tr("允许一次 (a)", "Allow Once (a)")) { model.resolve(approval, approved: true, rememberForSession: false) }
                    .buttonStyle(.tuiSuccess)
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                if approval.riskLevel < .critical {
                    Button(theme.tr("本会话允许", "Allow Session")) { model.resolve(approval, approved: true, rememberForSession: true) }
                        .buttonStyle(.tui)
                }
                Button(theme.tr("拒绝 (d)", "Deny (d)")) { model.resolve(approval, approved: false) }
                    .buttonStyle(.tuiDanger)
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Spacer()
                Text(approval.requestedAt, style: .relative).font(theme.mono(0.7)).foregroundStyle(theme.muted)
            }
        }
        .padding(.vertical, theme.space(12))
        .padding(.leading, theme.space(14) + theme.barWidth)
        .padding(.trailing, theme.space(12))
        .background(theme.panel, in: RoundedRectangle(cornerRadius: theme.radius))
        .overlay(RoundedRectangle(cornerRadius: theme.radius).strokeBorder(tint.opacity(0.5), lineWidth: theme.borderWidth))
        .leadingBar(tint)
        .clipShape(RoundedRectangle(cornerRadius: theme.radius))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
