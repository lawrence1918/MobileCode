import SwiftUI

// Reusable opencode-flavoured building blocks: hairline panels, bracket buttons, key hints, status dots.

struct TUIPanel: ViewModifier {
    @Environment(\.theme) private var theme
    var fill: Color?
    var stroke: Color?
    var padding: CGFloat = 12

    func body(content: Content) -> some View {
        content
            .padding(theme.space(padding))
            .background(fill ?? theme.panel, in: RoundedRectangle(cornerRadius: theme.radius))
            .overlay(
                RoundedRectangle(cornerRadius: theme.radius)
                    .strokeBorder(stroke ?? theme.borderSubtle, lineWidth: theme.borderWidth)
            )
    }
}

extension View {
    func tuiPanel(fill: Color? = nil, stroke: Color? = nil, padding: CGFloat = 12) -> some View {
        modifier(TUIPanel(fill: fill, stroke: stroke, padding: padding))
    }

    /// opencode signature: a thick colored bar on the left edge.
    func leadingBar(_ color: Color, width: CGFloat? = nil) -> some View {
        modifier(LeadingBar(color: color, width: width))
    }
}

private struct LeadingBar: ViewModifier {
    @Environment(\.theme) private var theme
    let color: Color
    let width: CGFloat?
    func body(content: Content) -> some View {
        content.overlay(alignment: .leading) {
            Rectangle().fill(color).frame(width: width ?? theme.barWidth)
        }
    }
}

/// `[ label ]` style button.
struct TUIButtonStyle: ButtonStyle {
    enum Kind { case primary, plain, danger, success }
    @Environment(\.theme) private var theme
    var kind: Kind = .plain

    func makeBody(configuration: Configuration) -> some View {
        let fg: Color
        let bg: Color
        switch kind {
        case .primary: fg = theme.onPrimary; bg = theme.primary
        case .plain: fg = theme.text; bg = theme.element
        case .danger: fg = theme.error; bg = theme.element
        case .success: fg = theme.success; bg = theme.element
        }
        return configuration.label
            .font(theme.mono(0.92, weight: .semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, theme.space(12))
            .padding(.vertical, theme.space(7))
            .background(bg.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: theme.radius))
            .overlay(RoundedRectangle(cornerRadius: theme.radius)
                .strokeBorder(kind == .primary ? .clear : theme.borderSubtle, lineWidth: theme.borderWidth))
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == TUIButtonStyle {
    static var tui: TUIButtonStyle { TUIButtonStyle() }
    static var tuiPrimary: TUIButtonStyle { TUIButtonStyle(kind: .primary) }
    static var tuiDanger: TUIButtonStyle { TUIButtonStyle(kind: .danger) }
    static var tuiSuccess: TUIButtonStyle { TUIButtonStyle(kind: .success) }
}

/// Muted `key action` hint, like opencode's footer (`ctrl+p commands`).
struct KeyHint: View {
    @Environment(\.theme) private var theme
    let key: String
    let label: String
    var body: some View {
        HStack(spacing: 4) {
            Text(key).foregroundStyle(theme.text)
            Text(label).foregroundStyle(theme.muted)
        }
        .font(theme.mono(0.8))
    }
}

struct StatusDot: View {
    let color: Color
    var pulsing = false
    @State private var on = false
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .opacity(pulsing ? (on ? 1 : 0.3) : 1)
            .onAppear {
                guard pulsing else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever()) { on = true }
            }
    }
}

/// Small bordered chip used for provider / model / branch tags.
struct Chip: View {
    @Environment(\.theme) private var theme
    let text: String
    var icon: String?
    var color: Color?
    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).font(.system(size: 10, weight: .semibold)) }
            Text(text).lineLimit(1)
        }
        .font(theme.mono(0.78, weight: .medium))
        .foregroundStyle(color ?? theme.muted)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .overlay(RoundedRectangle(cornerRadius: theme.radius).strokeBorder((color ?? theme.border).opacity(0.6), lineWidth: 1))
    }
}

/// Section title in the `── title ──` TUI idiom.
struct RuleHeader: View {
    @Environment(\.theme) private var theme
    let title: String
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(theme.borderSubtle).frame(width: 12, height: 1)
            Text(title).font(theme.mono(0.8, weight: .semibold)).foregroundStyle(theme.muted).textCase(.uppercase)
            Rectangle().fill(theme.borderSubtle).frame(height: 1)
        }
    }
}

/// Block-letter wordmark rendered with the theme's mono font.
struct Wordmark: View {
    @Environment(\.theme) private var theme
    var scale: CGFloat = 1
    private let left = [
        "█▀▄▀█ █▀█ █▄▄ █ █   █▀▀",
        "█ ▀ █ █▄█ █▄█ █ █▄▄ ██▄",
    ]
    private let right = [
        "█▀▀ █▀█ █▀▄ █▀▀",
        "█▄▄ █▄█ █▄▀ ██▄",
    ]
    var body: some View {
        HStack(spacing: 10 * scale) {
            VStack(alignment: .leading, spacing: 0) { ForEach(left, id: \.self) { Text($0) } }
                .foregroundStyle(theme.muted)
            VStack(alignment: .leading, spacing: 0) { ForEach(right, id: \.self) { Text($0) } }
                .foregroundStyle(theme.text)
        }
        .font(.system(size: 15 * scale, weight: .bold, design: .monospaced))
        .fixedSize()
    }
}

/// Root background: theme bg plus optional skin wallpaper.
struct ThemedBackground: View {
    @Environment(\.theme) private var theme
    var body: some View {
        ZStack {
            theme.bg
            if let wp = theme.wallpaper {
                Image(uiImage: wp).resizable().scaledToFill()
                    .opacity(theme.skin.wallpaperOpacity)
                    .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
    }
}
