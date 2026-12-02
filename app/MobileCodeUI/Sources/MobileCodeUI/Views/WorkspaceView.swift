import SwiftUI
import MobileCodeCore

enum SheetRoute: Identifiable, Equatable {
    case newSession
    case settings
    case skins
    case handoff(String)
    case modelSettings(String)
    case palette
    case mediaList

    var id: String {
        switch self {
        case .newSession: return "new"
        case .settings: return "settings"
        case .skins: return "skins"
        case .handoff(let s): return "handoff-\(s)"
        case .modelSettings(let s): return "model-\(s)"
        case .palette: return "palette"
        case .mediaList: return "media"
        }
    }
}

/// Actions shared by the chat column, sidebar, palette and slash commands.
struct WorkspaceActions {
    // Closures are invoked from views on the main actor.
    var route: (SheetRoute) -> Void
    var toggleSidebar: () -> Void
    var layout: LayoutClass
}

private struct WorkspaceActionsKey: EnvironmentKey {
    static let defaultValue = WorkspaceActions(route: { _ in }, toggleSidebar: {}, layout: .compact)
}

extension EnvironmentValues {
    var workspace: WorkspaceActions {
        get { self[WorkspaceActionsKey.self] }
        set { self[WorkspaceActionsKey.self] = newValue }
    }
}

/// Adaptive shell.
/// - compact (iPhone / folded Duo / narrow multitasking): chat full-width, media pops up as a card above the
///   composer; tapping it opens a fullscreen cover. Sessions live in a slide-over drawer.
/// - wide (iPad / unfolded Duo): optional session sidebar + chat, and media docks into the right half of the window
///   automatically when it is produced.
struct WorkspaceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.horizontalSizeClass) private var hsc

    @State private var sheet: SheetRoute?
    @State private var sidebarPinned = true
    @State private var drawerOpen = false

    var body: some View {
        GeometryReader { geo in
            let layout = LayoutClass.resolve(width: geo.size.width, horizontalSizeClass: hsc)
            let actions = WorkspaceActions(
                route: { r in drawerOpen = false; sheet = r },
                toggleSidebar: { toggleSidebar(layout) },
                layout: layout
            )
            Group {
                switch layout {
                case .wide: wide(size: geo.size)
                case .compact: compact
                }
            }
            .overlay { drawer(width: geo.size.width) }
            .environment(\.workspace, actions)
            .background(shortcuts(actions))
            .onAppear { model.media.layoutChanged(to: layout) }
            .onChange(of: layout) { _, new in
                model.media.layoutChanged(to: new)
                drawerOpen = false
            }
        }
        .sheet(item: $sheet) { route in
            Themed { sheetContent(route) }
                .environment(\.workspace, WorkspaceActions(route: { sheet = $0 }, toggleSidebar: {}, layout: model.media.layout))
        }
        .fullScreenCover(item: Binding(get: { model.media.fullscreenItem },
                                       set: { model.media.fullscreenItem = $0 })) { item in
            Themed { MediaFullscreenView(itemID: item.id) }
        }
    }

    // MARK: Layouts

    private func wide(size: CGSize) -> some View {
        let paneOpen = model.media.isPaneOpen
        let inlineSidebar = sidebarPinned && !paneOpen
        return HStack(spacing: 0) {
            if inlineSidebar {
                SessionSidebar()
                    .frame(width: min(300, max(240, size.width * 0.24)))
                    .transition(.move(edge: .leading).combined(with: .opacity))
                VRule()
            }
            ChatColumn()
                .frame(maxWidth: .infinity)
            if paneOpen {
                VRule()
                MediaPane()
                    .frame(width: (size.width / 2).rounded())
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.88), value: paneOpen)
        .animation(.spring(response: 0.38, dampingFraction: 0.88), value: inlineSidebar)
    }

    private var compact: some View {
        ChatColumn()
    }

    @ViewBuilder private func drawer(width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            if drawerOpen {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .onTapGesture { withAnimation(.snappy) { drawerOpen = false } }
                    .transition(.opacity)
                SessionSidebar(onPick: { withAnimation(.snappy) { drawerOpen = false } })
                    .frame(width: min(330, width * 0.86))
                    .background(theme.panel.ignoresSafeArea())
                    .overlay(alignment: .trailing) { VRule() }
                    .transition(.move(edge: .leading))
                    .gesture(DragGesture().onEnded { v in
                        if v.translation.width < -60 { withAnimation(.snappy) { drawerOpen = false } }
                    })
            }
        }
        .animation(.snappy, value: drawerOpen)
    }

    private func toggleSidebar(_ layout: LayoutClass) {
        withAnimation(.snappy) {
            if layout == .wide && !model.media.isPaneOpen { sidebarPinned.toggle() }
            else { drawerOpen.toggle() }
        }
    }

    @ViewBuilder private func sheetContent(_ route: SheetRoute) -> some View {
        switch route {
        case .newSession: NewSessionSheet()
        case .settings: SettingsView()
        case .skins: NavigationStack { SkinGalleryView() }
        case .handoff(let id): HandoffSheet(sessionID: id)
        case .modelSettings(let id): SessionModelSheet(sessionID: id)
        case .palette: CommandPalette()
        case .mediaList: MediaListSheet()
        }
    }

    /// Hardware keyboard shortcuts (iPad / Duo with keyboard), modelled on opencode's leader keys.
    private func shortcuts(_ a: WorkspaceActions) -> some View {
        ZStack {
            Button("") { a.route(.palette) }.keyboardShortcut("k", modifiers: .command)
            Button("") { a.route(.newSession) }.keyboardShortcut("n", modifiers: .command)
            Button("") { a.route(.settings) }.keyboardShortcut(",", modifiers: .command)
            Button("") { a.toggleSidebar() }.keyboardShortcut("b", modifiers: .command)
            Button("") { model.media.togglePane() }.keyboardShortcut("\\", modifiers: .command)
            Button("") { model.interrupt() }.keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0)
        .accessibilityHidden(true)
    }
}

struct VRule: View {
    @Environment(\.theme) private var theme
    var body: some View { Rectangle().fill(theme.borderSubtle).frame(width: theme.borderWidth).ignoresSafeArea(edges: .vertical) }
}

struct HRule: View {
    @Environment(\.theme) private var theme
    var body: some View { Rectangle().fill(theme.borderSubtle).frame(height: theme.borderWidth) }
}
