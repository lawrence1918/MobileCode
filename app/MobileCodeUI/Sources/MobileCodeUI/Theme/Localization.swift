import Foundation

/// App display language selectable live in Settings → Appearance → Language.
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case en

    public var id: String { rawValue }

    public var isEnglish: Bool {
        switch self {
        case .en: return true
        case .zhHans: return false
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "zh"
            return !preferred.hasPrefix("zh")
        }
    }

    public var locale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        case .zhHans: return Locale(identifier: "zh-Hans")
        case .en: return Locale(identifier: "en")
        }
    }

    public var label: String {
        switch self {
        case .system: return L10n.tr("跟随系统", "System")
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }
}

/// Lightweight live localization helper synchronized with `ThemeManager.language`.
public enum L10n {
    public static let defaultsKey = "mc.language"

    public static var current: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .system
    }

    public static var isEnglish: Bool { current.isEnglish }

    @inline(__always)
    public static func tr(_ zh: String, _ en: String) -> String {
        isEnglish ? en : zh
    }
}
