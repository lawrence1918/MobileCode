import SwiftUI

/// Resolved theme for the current skin + color scheme. Read it with `@Environment(\.theme)`.
public struct Theme {
    public let skin: Skin
    public let scheme: ColorScheme
    public let p: SkinPalette
    public let wallpaper: UIImage?
    public let language: AppLanguage

    public init(skin: Skin, scheme: ColorScheme, wallpaper: UIImage? = nil, language: AppLanguage = L10n.current) {
        self.skin = skin
        self.scheme = scheme
        self.p = skin.palette(for: scheme)
        self.wallpaper = wallpaper
        self.language = language
    }

    /// Live-switches localized strings whenever `ThemeManager.language` changes.
    @inline(__always)
    public func tr(_ zh: String, _ en: String) -> String {
        language.isEnglish ? en : zh
    }

    // Colors
    public var bg: Color { p.background.color }
    public var panel: Color { p.backgroundPanel.color }
    public var element: Color { p.backgroundElement.color }
    public var text: Color { p.text.color }
    public var muted: Color { p.textMuted.color }
    public var primary: Color { p.primary.color }
    public var secondary: Color { p.secondary.color }
    public var accent: Color { p.accent.color }
    public var success: Color { p.success.color }
    public var warning: Color { p.warning.color }
    public var error: Color { p.error.color }
    public var info: Color { p.info.color }
    public var border: Color { p.border.color }
    public var borderActive: Color { p.borderActive.color }
    public var borderSubtle: Color { p.borderSubtle.color }
    /// Legible foreground to place on top of `primary`.
    public var onPrimary: Color { p.primary.luminance > 0.4 ? Color.black : Color.white }

    // Shape
    public var radius: CGFloat { skin.shape.cornerRadius }
    public var borderWidth: CGFloat { skin.shape.borderWidth }
    public var barWidth: CGFloat { skin.shape.accentBarWidth }
    public func space(_ v: CGFloat) -> CGFloat { (v * skin.shape.density.scale).rounded() }

    // Typography
    public func mono(_ scale: CGFloat = 1, weight: Font.Weight = .regular) -> Font {
        font(family: skin.typography.monoFamily, size: skin.typography.baseSize * scale, weight: weight)
    }

    public func prose(_ scale: CGFloat = 1, weight: Font.Weight = .regular) -> Font {
        font(family: skin.typography.proseFamily, size: skin.typography.baseSize * scale, weight: weight)
    }

    public var lineSpacing: CGFloat { skin.typography.lineSpacing }

    private func font(family: SkinFontFamily, size: CGFloat, weight: Font.Weight) -> Font {
        switch family {
        case .systemMono: return .system(size: size, weight: weight, design: .monospaced)
        case .menlo: return .custom("Menlo", fixedSize: size).weight(weight)
        case .courier: return .custom("Courier New", fixedSize: size).weight(weight)
        case .systemDefault: return .system(size: size, weight: weight, design: .default)
        case .rounded: return .system(size: size, weight: weight, design: .rounded)
        case .custom:
            if let name = skin.typography.customFontName, !name.isEmpty {
                return .custom(name, fixedSize: size).weight(weight)
            }
            return .system(size: size, weight: weight, design: .monospaced)
        }
    }

    public static let fallback = Theme(skin: BuiltInSkins.opencode, scheme: .dark)
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme.fallback
}

public extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

/// Injects the resolved theme for the active color scheme and forces the preferred scheme.
struct ThemeHost<Content: View>: View {
    @Bindable var manager: ThemeManager
    @Environment(\.colorScheme) private var systemScheme
    @ViewBuilder var content: Content

    var body: some View {
        let scheme = manager.appearance.colorScheme ?? systemScheme
        let theme = manager.theme(for: scheme)
        content
            .environment(\.theme, theme)
            .environment(\.locale, manager.language.locale)
            .tint(theme.primary)
            .preferredColorScheme(manager.appearance.colorScheme)
    }
}
