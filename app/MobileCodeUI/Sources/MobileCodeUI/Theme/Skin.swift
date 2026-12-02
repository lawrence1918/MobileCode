import SwiftUI
import UIKit

// MARK: - ThemeColor

/// Hex-backed color that round-trips through JSON (`#RRGGBB` or `#RRGGBBAA`).
public struct ThemeColor: Codable, Hashable, Sendable, ExpressibleByStringLiteral {
    public var hex: String

    public init(_ hex: String) { self.hex = ThemeColor.normalize(hex) ?? "#FF00FF" }
    public init(stringLiteral value: String) { self.init(value) }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self.init(try c.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(hex)
    }

    public init(_ color: Color) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        func h(_ v: CGFloat) -> String { String(format: "%02X", Int((min(max(v, 0), 1) * 255).rounded())) }
        hex = "#" + h(r) + h(g) + h(b) + (a < 0.999 ? h(a) : "")
    }

    /// Returns a normalized `#RRGGBB[AA]` string or nil if `raw` is not a hex color.
    public static func normalize(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6 || s.count == 8, s.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + s
    }

    private var components: (Double, Double, Double, Double) {
        let s = hex.dropFirst()
        let v = UInt64(s, radix: 16) ?? 0
        if s.count == 8 {
            return (Double((v >> 24) & 0xFF) / 255, Double((v >> 16) & 0xFF) / 255,
                    Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255)
        }
        return (Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255, 1)
    }

    public var color: Color {
        let (r, g, b, a) = components
        return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    /// Relative luminance – used to pick legible foregrounds on colored fills.
    public var luminance: Double {
        let (r, g, b, _) = components
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
}

// MARK: - Palette

/// Color slots mirror opencode's theme keys so opencode theme JSON can be imported 1:1.
public struct SkinPalette: Codable, Hashable, Sendable {
    public var background: ThemeColor
    public var backgroundPanel: ThemeColor
    public var backgroundElement: ThemeColor
    public var text: ThemeColor
    public var textMuted: ThemeColor
    public var primary: ThemeColor
    public var secondary: ThemeColor
    public var accent: ThemeColor
    public var success: ThemeColor
    public var warning: ThemeColor
    public var error: ThemeColor
    public var info: ThemeColor
    public var border: ThemeColor
    public var borderActive: ThemeColor
    public var borderSubtle: ThemeColor
    public var diffAdded: ThemeColor
    public var diffRemoved: ThemeColor
    public var diffAddedBg: ThemeColor
    public var diffRemovedBg: ThemeColor

    /// Ordered, labelled slots for the skin editor and the opencode codec.
    public static let slots: [(key: String, label: String, enLabel: String, path: WritableKeyPath<SkinPalette, ThemeColor>)] = [
        ("background", "背景", "Background", \.background),
        ("backgroundPanel", "面板", "Panel", \.backgroundPanel),
        ("backgroundElement", "元素", "Element", \.backgroundElement),
        ("text", "正文", "Text", \.text),
        ("textMuted", "次要文字", "Muted Text", \.textMuted),
        ("primary", "主色", "Primary", \.primary),
        ("secondary", "辅色", "Secondary", \.secondary),
        ("accent", "强调", "Accent", \.accent),
        ("success", "成功", "Success", \.success),
        ("warning", "警告", "Warning", \.warning),
        ("error", "错误", "Error", \.error),
        ("info", "信息", "Info", \.info),
        ("border", "边框", "Border", \.border),
        ("borderActive", "激活边框", "Active Border", \.borderActive),
        ("borderSubtle", "弱边框", "Subtle Border", \.borderSubtle),
        ("diffAdded", "Diff 新增", "Diff Added", \.diffAdded),
        ("diffRemoved", "Diff 删除", "Diff Removed", \.diffRemoved),
        ("diffAddedBg", "Diff 新增底色", "Diff Added Bg", \.diffAddedBg),
        ("diffRemovedBg", "Diff 删除底色", "Diff Removed Bg", \.diffRemovedBg),
    ]
}

// MARK: - Typography & Shape

public enum SkinFontFamily: String, Codable, CaseIterable, Sendable, Identifiable {
    case systemMono, menlo, courier, systemDefault, rounded, custom
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .systemMono: return "SF Mono"
        case .menlo: return "Menlo"
        case .courier: return "Courier New"
        case .systemDefault: return L10n.tr("系统无衬线", "System Sans")
        case .rounded: return L10n.tr("系统圆体", "System Rounded")
        case .custom: return L10n.tr("自定义字体名", "Custom Font Name")
        }
    }
}

public struct SkinTypography: Codable, Hashable, Sendable {
    /// Font used for code, terminal, tool output and chrome (opencode is all-mono).
    public var monoFamily: SkinFontFamily
    /// Font used for assistant prose. `.systemMono` keeps the pure TUI look.
    public var proseFamily: SkinFontFamily
    public var customFontName: String?
    public var baseSize: CGFloat
    public var lineSpacing: CGFloat

    public init(monoFamily: SkinFontFamily = .systemMono, proseFamily: SkinFontFamily = .systemMono,
                customFontName: String? = nil, baseSize: CGFloat = 14, lineSpacing: CGFloat = 3) {
        self.monoFamily = monoFamily
        self.proseFamily = proseFamily
        self.customFontName = customFontName
        self.baseSize = baseSize
        self.lineSpacing = lineSpacing
    }
}

public enum SkinDensity: String, Codable, CaseIterable, Sendable, Identifiable {
    case compact, regular, comfortable
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .compact: return L10n.tr("紧凑", "Compact")
        case .regular: return L10n.tr("标准", "Regular")
        case .comfortable: return L10n.tr("宽松", "Comfortable")
        }
    }
    public var scale: CGFloat {
        switch self { case .compact: return 0.75; case .regular: return 1; case .comfortable: return 1.3 }
    }
}

public struct SkinShape: Codable, Hashable, Sendable {
    /// opencode's TUI is square; > 0 gives a softer, card-like look.
    public var cornerRadius: CGFloat
    public var borderWidth: CGFloat
    /// Width of the colored bar on the left of user messages (opencode signature).
    public var accentBarWidth: CGFloat
    public var density: SkinDensity

    public init(cornerRadius: CGFloat = 2, borderWidth: CGFloat = 1, accentBarWidth: CGFloat = 3, density: SkinDensity = .regular) {
        self.cornerRadius = cornerRadius
        self.borderWidth = borderWidth
        self.accentBarWidth = accentBarWidth
        self.density = density
    }
}

// MARK: - Skin

public struct Skin: Codable, Hashable, Sendable, Identifiable {
    public static let formatVersion = 1

    public var id: String
    public var name: String
    public var author: String?
    public var isBuiltIn: Bool
    public var dark: SkinPalette
    public var light: SkinPalette
    public var typography: SkinTypography
    public var shape: SkinShape
    /// Optional wallpaper image stored next to the skin JSON (`Skins/<id>.<ext>`).
    public var wallpaperFileName: String?
    public var wallpaperOpacity: Double
    public var version: Int

    public init(id: String, name: String, author: String? = nil, isBuiltIn: Bool = false,
                dark: SkinPalette, light: SkinPalette,
                typography: SkinTypography = .init(), shape: SkinShape = .init(),
                wallpaperFileName: String? = nil, wallpaperOpacity: Double = 0.15) {
        self.id = id
        self.name = name
        self.author = author
        self.isBuiltIn = isBuiltIn
        self.dark = dark
        self.light = light
        self.typography = typography
        self.shape = shape
        self.wallpaperFileName = wallpaperFileName
        self.wallpaperOpacity = wallpaperOpacity
        self.version = Skin.formatVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        author = try c.decodeIfPresent(String.self, forKey: .author)
        isBuiltIn = false // imported skins are never built-in
        dark = try c.decode(SkinPalette.self, forKey: .dark)
        light = try c.decodeIfPresent(SkinPalette.self, forKey: .light) ?? dark
        typography = try c.decodeIfPresent(SkinTypography.self, forKey: .typography) ?? .init()
        shape = try c.decodeIfPresent(SkinShape.self, forKey: .shape) ?? .init()
        wallpaperFileName = try c.decodeIfPresent(String.self, forKey: .wallpaperFileName)
        wallpaperOpacity = try c.decodeIfPresent(Double.self, forKey: .wallpaperOpacity) ?? 0.15
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Skin.formatVersion
    }

    public func palette(for scheme: ColorScheme) -> SkinPalette { scheme == .dark ? dark : light }
}
