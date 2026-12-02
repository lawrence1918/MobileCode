import SwiftUI
import MobileCodeCore

// MARK: - Wide: right-half pane

/// Docked media pane for iPad / unfolded iPhone Duo. Occupies exactly the right half of the window
/// (the width is set by `WorkspaceView`). Multiple items appear as tabs.
struct MediaPane: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            ForEach(model.media.items) { item in
                                MediaTab(item: item, selected: item.id == model.media.paneItemID)
                                    .id(item.id)
                            }
                        }
                    }
                    .onChange(of: model.media.paneItemID) { _, id in
                        withAnimation { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                Spacer(minLength: 0)
                IconButton(system: "xmark", label: theme.tr("关闭媒体面板", "Close media pane")) { model.media.closePane() }
                    .padding(.trailing, 6)
            }
            .frame(height: 42)
            .background(theme.panel)
            HRule()
            if let item = model.media.paneItem {
                MediaContentView(item: item)
                    .id(item.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("no media").font(theme.mono(0.85)).foregroundStyle(theme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(theme.bg)
    }
}

private struct MediaTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let item: MediaItem
    let selected: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: item.icon).font(.system(size: 10, weight: .semibold))
            Text(item.title).lineLimit(1)
            Button { withAnimation(.snappy) { model.media.remove(item) } } label: {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(theme.muted)
                    .frame(width: 16, height: 16)
            }
        }
        .font(theme.mono(0.8, weight: selected ? .semibold : .regular))
        .foregroundStyle(selected ? theme.text : theme.muted)
        .padding(.leading, 12).padding(.trailing, 6)
        .frame(maxHeight: .infinity)
        .background(selected ? theme.bg : .clear)
        .overlay(alignment: .top) { Rectangle().fill(selected ? theme.primary : .clear).frame(height: 2) }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.snappy) { model.media.paneItemID = item.id } }
    }
}

// MARK: - Compact: floating card → fullscreen

/// Card that pops up above the composer on iPhone when a session produces media. Tap → fullscreen,
/// swipe down / × → dismiss (the item remains available in the media list and inline in the transcript).
struct MediaCardDock: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var drag: CGFloat = 0

    var body: some View {
        ZStack {
            if let item = model.media.cardItem {
                MediaCard(item: item, others: model.media.items.count - 1)
                    .offset(y: max(0, drag))
                    .opacity(1 - Double(max(0, drag)) / 200)
                    .gesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { drag = $0.translation.height }
                            .onEnded { v in
                                if v.translation.height > 60 { model.media.dismissCard() }
                                else if v.translation.height < -50 { model.media.open(item) }
                                withAnimation(.snappy) { drag = 0 }
                            }
                    )
                    .onTapGesture { model.media.open(item) }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Animate only appear / disappear; swapping between items updates the card in place.
        .animation(.spring(response: 0.4, dampingFraction: 0.82), value: model.media.cardItemID == nil)
    }
}

struct MediaCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let item: MediaItem
    let others: Int

    var body: some View {
        HStack(spacing: 12) {
            MediaThumbnail(item: item)
                .frame(width: 78, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: max(theme.radius, 2)))
                .overlay(RoundedRectangle(cornerRadius: max(theme.radius, 2)).strokeBorder(theme.borderSubtle, lineWidth: 1))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.kindLabel).font(theme.mono(0.7, weight: .bold)).foregroundStyle(theme.primary)
                    if others > 0 { Text(verbatim: "+\(others)").font(theme.mono(0.7)).foregroundStyle(theme.muted) }
                }
                Text(item.title).font(theme.mono(0.92, weight: .semibold)).foregroundStyle(theme.text).lineLimit(1)
                Text(item.subtitle).font(theme.mono(0.75)).foregroundStyle(theme.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            VStack {
                Button { model.media.dismissCard() } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(theme.muted)
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel(theme.tr("收起", "Dismiss"))
                Spacer()
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 11)).foregroundStyle(theme.muted)
            }
            .frame(height: 64)
        }
        .frame(height: 64)
        .padding(10)
        .background(theme.panel, in: RoundedRectangle(cornerRadius: max(theme.radius, 6)))
        .overlay(RoundedRectangle(cornerRadius: max(theme.radius, 6)).strokeBorder(theme.border, lineWidth: theme.borderWidth))
        .shadow(color: .black.opacity(theme.scheme == .dark ? 0.5 : 0.15), radius: 18, y: 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(theme.tr("轻点全屏查看", "Tap to view fullscreen"))
    }
}

/// Fullscreen presentation on compact layouts. Drag the header down to dismiss.
struct MediaFullscreenView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let itemID: UUID
    @State private var drag: CGFloat = 0

    var body: some View {
        let item = model.media.item(model.media.fullscreenItem?.id ?? itemID)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down").font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                }
                .foregroundStyle(theme.text)
                .accessibilityLabel(theme.tr("关闭", "Close"))
                VStack(alignment: .leading, spacing: 1) {
                    Text(item?.title ?? "").font(theme.mono(0.95, weight: .semibold)).foregroundStyle(theme.text).lineLimit(1)
                    Text(item?.subtitle ?? "").font(theme.mono(0.72)).foregroundStyle(theme.muted).lineLimit(1)
                }
                Spacer()
                if model.media.items.count > 1 {
                    Menu {
                        ForEach(model.media.items) { other in
                            Button { model.media.fullscreenItem = other } label: { Label(other.title, systemImage: other.icon) }
                        }
                    } label: {
                        Image(systemName: "square.stack").frame(width: 34, height: 34)
                    }
                    .foregroundStyle(theme.text)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(theme.panel)
            .contentShape(Rectangle())
            .gesture(DragGesture().onChanged { drag = max(0, $0.translation.height) }
                .onEnded { v in
                    if v.translation.height > 100 { dismiss() }
                    withAnimation(.snappy) { drag = 0 }
                })
            HRule()
            if let item {
                MediaContentView(item: item).id(item.id)
            }
        }
        .offset(y: drag)
    }
}

// MARK: - Inline transcript entry

struct InlineMediaRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.workspace) private var workspace
    let item: MediaItem

    var body: some View {
        let isShown = workspace.layout == .wide && model.media.isPaneOpen && model.media.paneItemID == item.id
        Button { model.media.open(item) } label: {
            HStack(spacing: 10) {
                MediaThumbnail(item: item)
                    .frame(width: 56, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: max(theme.radius, 2)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(theme.mono(0.85, weight: .semibold)).foregroundStyle(theme.text).lineLimit(1)
                    Text(item.subtitle).font(theme.mono(0.72)).foregroundStyle(theme.muted).lineLimit(1)
                }
                Spacer()
                Text(isShown ? "showing →" : (workspace.layout == .wide ? "open →" : "tap to expand"))
                    .font(theme.mono(0.72))
                    .foregroundStyle(isShown ? theme.primary : theme.muted)
            }
            .tuiPanel(stroke: isShown ? theme.primary.opacity(0.6) : nil, padding: 8)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Thumbnails

struct MediaThumbnail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let item: MediaItem

    var body: some View {
        ZStack {
            theme.element
            switch item.kind {
            case .image(let url):
                if let img = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else { glyph }
            case .diff(let files):
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "+\(files.reduce(0) { $0 + $1.additions })").foregroundStyle(theme.p.diffAdded.color)
                    Text(verbatim: "−\(files.reduce(0) { $0 + $1.deletions })").foregroundStyle(theme.p.diffRemoved.color)
                }
                .font(.system(size: 12, weight: .bold, design: .monospaced))
            case .terminal:
                Text(model.terminal.tail)
                    .font(.system(size: 5, design: .monospaced))
                    .foregroundStyle(theme.text.opacity(0.8))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(3)
            default:
                glyph
            }
        }
        .clipped()
    }

    private var glyph: some View {
        Image(systemName: item.icon).font(.system(size: 18)).foregroundStyle(theme.primary)
    }
}

// MARK: - Media list (compact)

struct MediaListSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(model.media.items.reversed()) { item in
                        Button {
                            dismiss()
                            Task { try? await Task.sleep(for: .milliseconds(350)); model.media.open(item) }
                        } label: {
                            MediaCard(item: item, others: 0)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) { model.media.remove(item) } label: { Label(theme.tr("移除", "Remove"), systemImage: "trash") }
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle(theme.tr("媒体", "Media"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(theme.tr("完成", "Done")) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
