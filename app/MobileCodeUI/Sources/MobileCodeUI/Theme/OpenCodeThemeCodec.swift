import Foundation

/// Imports / exports opencode's theme JSON format (https://opencode.ai/theme.json):
/// ```json
/// { "defs": { "nord8": "#88C0D0" },
///   "theme": { "primary": { "dark": "nord8", "light": "#5E81AC" }, "text": "#ECEFF4" } }
/// ```
/// Values may be hex strings, references into `defs`, or `{dark, light}` variants.
/// Unsupported values (ANSI integers, "none") fall back to the base skin's slot.
public enum OpenCodeThemeCodec {
    public enum CodecError: LocalizedError {
        case notAThemeFile
        public var errorDescription: String? { L10n.tr("不是有效的 opencode 主题或 MobileCode 皮肤 JSON", "Not a valid opencode theme or MobileCode skin JSON") }
    }

    public static func looksLikeOpenCodeTheme(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return obj["theme"] is [String: Any]
    }

    public static func decode(_ data: Data, name: String, base: Skin = BuiltInSkins.opencode) throws -> Skin {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let theme = root["theme"] as? [String: Any] else { throw CodecError.notAThemeFile }
        let defs = (root["defs"] as? [String: Any]) ?? [:]

        func resolve(_ value: Any?, depth: Int = 0) -> String? {
            guard depth < 8, let value else { return nil }
            if let s = value as? String {
                if let hex = ThemeColor.normalize(s) { return hex }
                return resolve(defs[s], depth: depth + 1)
            }
            return nil
        }

        var dark = base.dark
        var light = base.light
        for slot in SkinPalette.slots {
            guard let raw = theme[slot.key] else { continue }
            if let variants = raw as? [String: Any] {
                if let d = resolve(variants["dark"]) { dark[keyPath: slot.path] = ThemeColor(d) }
                if let l = resolve(variants["light"]) { light[keyPath: slot.path] = ThemeColor(l) }
            } else if let both = resolve(raw) {
                dark[keyPath: slot.path] = ThemeColor(both)
                light[keyPath: slot.path] = ThemeColor(both)
            }
        }

        var skin = base
        skin.id = "custom-" + UUID().uuidString.prefix(8).lowercased()
        skin.name = name
        skin.author = nil
        skin.isBuiltIn = false
        skin.dark = dark
        skin.light = light
        skin.wallpaperFileName = nil
        return skin
    }

    /// Emits a theme file opencode itself can load (`~/.config/opencode/themes/<name>.json`).
    public static func encode(_ skin: Skin) throws -> Data {
        var theme: [String: Any] = [:]
        for slot in SkinPalette.slots {
            theme[slot.key] = [
                "dark": String(skin.dark[keyPath: slot.path].hex.prefix(7)),
                "light": String(skin.light[keyPath: slot.path].hex.prefix(7)),
            ]
        }
        let root: [String: Any] = ["$schema": "https://opencode.ai/theme.json", "theme": theme]
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}
