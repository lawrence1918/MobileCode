import SwiftUI
import Observation

public enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, dark, light
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .system: return L10n.tr("跟随系统", "System")
        case .dark: return L10n.tr("深色", "Dark")
        case .light: return L10n.tr("浅色", "Light")
        }
    }
    public var colorScheme: ColorScheme? {
        switch self { case .system: return nil; case .dark: return .dark; case .light: return .light }
    }
}

/// Owns the skin catalogue (built-in + user skins on disk) and the current selection.
/// User skins live in `Application Support/Skins/<id>.json` (+ optional wallpaper image).
@MainActor
@Observable
public final class ThemeManager {
    public private(set) var customSkins: [Skin] = []
    public var selectedSkinID: String {
        didSet { UserDefaults.standard.set(selectedSkinID, forKey: Keys.selected) }
    }
    public var appearance: AppearanceMode {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance) }
    }
    public var language: AppLanguage {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: L10n.defaultsKey) }
    }
    /// Cache of decoded wallpapers keyed by file name.
    private var wallpaperCache: [String: UIImage] = [:]

    private enum Keys {
        static let selected = "mc.skin.selected"
        static let appearance = "mc.skin.appearance"
    }

    public let skinsDirectory: URL

    public init(skinsDirectory: URL? = nil) {
        let dir = skinsDirectory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Skins", isDirectory: true)
        self.skinsDirectory = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        selectedSkinID = UserDefaults.standard.string(forKey: Keys.selected) ?? BuiltInSkins.defaultID
        appearance = AppearanceMode(rawValue: UserDefaults.standard.string(forKey: Keys.appearance) ?? "") ?? .dark
        language = AppLanguage(rawValue: UserDefaults.standard.string(forKey: L10n.defaultsKey) ?? "") ?? .system
        reloadCustomSkins()
    }

    public var allSkins: [Skin] { BuiltInSkins.all + customSkins }

    public var currentSkin: Skin {
        allSkins.first { $0.id == selectedSkinID } ?? BuiltInSkins.opencode
    }

    public func theme(for scheme: ColorScheme) -> Theme {
        let skin = currentSkin
        return Theme(skin: skin, scheme: scheme, wallpaper: wallpaper(for: skin), language: language)
    }

    // MARK: CRUD

    public func reloadCustomSkins() {
        let files = (try? FileManager.default.contentsOfDirectory(at: skinsDirectory, includingPropertiesForKeys: nil)) ?? []
        customSkins = files
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(Skin.self, from: Data(contentsOf: $0)) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// Creates an editable copy of any skin (built-in skins are read-only).
    @discardableResult
    public func duplicate(_ skin: Skin) -> Skin {
        var copy = skin
        copy.id = "custom-" + UUID().uuidString.prefix(8).lowercased()
        copy.name = skin.name + L10n.tr(" 副本", " Copy")
        copy.isBuiltIn = false
        if let wp = skin.wallpaperFileName,
           let data = try? Data(contentsOf: skinsDirectory.appendingPathComponent(wp)) {
            copy.wallpaperFileName = nil
            setWallpaper(data, for: &copy)
        }
        save(copy)
        return copy
    }

    public func save(_ skin: Skin) {
        guard !skin.isBuiltIn else { return }
        let url = skinsDirectory.appendingPathComponent("\(skin.id).json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(skin).write(to: url, options: .atomic)
        reloadCustomSkins()
    }

    public func delete(_ skin: Skin) {
        guard !skin.isBuiltIn else { return }
        try? FileManager.default.removeItem(at: skinsDirectory.appendingPathComponent("\(skin.id).json"))
        if let wp = skin.wallpaperFileName {
            try? FileManager.default.removeItem(at: skinsDirectory.appendingPathComponent(wp))
            wallpaperCache[wp] = nil
        }
        if selectedSkinID == skin.id { selectedSkinID = BuiltInSkins.defaultID }
        reloadCustomSkins()
    }

    // MARK: Import / Export

    /// Accepts a MobileCode skin JSON or an opencode theme JSON.
    @discardableResult
    public func importSkin(from data: Data, suggestedName: String) throws -> Skin {
        var skin: Skin
        if let native = try? JSONDecoder().decode(Skin.self, from: data) {
            skin = native
            skin.id = "custom-" + UUID().uuidString.prefix(8).lowercased()
            skin.wallpaperFileName = nil
        } else {
            skin = try OpenCodeThemeCodec.decode(data, name: suggestedName)
        }
        save(skin)
        return skin
    }

    public func exportNative(_ skin: Skin) -> Data {
        var s = skin
        s.isBuiltIn = false
        s.wallpaperFileName = nil
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? enc.encode(s)) ?? Data()
    }

    public func exportOpenCode(_ skin: Skin) -> Data {
        (try? OpenCodeThemeCodec.encode(skin)) ?? Data()
    }

    // MARK: Wallpaper

    public func setWallpaper(_ imageData: Data?, for skin: inout Skin) {
        if let old = skin.wallpaperFileName {
            try? FileManager.default.removeItem(at: skinsDirectory.appendingPathComponent(old))
            wallpaperCache[old] = nil
        }
        guard let imageData, let image = UIImage(data: imageData),
              let jpeg = image.jpegData(compressionQuality: 0.85) else {
            skin.wallpaperFileName = nil
            return
        }
        let name = "\(skin.id)-\(UUID().uuidString.prefix(6)).jpg"
        try? jpeg.write(to: skinsDirectory.appendingPathComponent(name), options: .atomic)
        skin.wallpaperFileName = name
    }

    public func wallpaper(for skin: Skin) -> UIImage? {
        guard let name = skin.wallpaperFileName else { return nil }
        if let cached = wallpaperCache[name] { return cached }
        let img = UIImage(contentsOfFile: skinsDirectory.appendingPathComponent(name).path)
        wallpaperCache[name] = img
        return img
    }
}
