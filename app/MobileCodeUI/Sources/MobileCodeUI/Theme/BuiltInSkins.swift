import Foundation

/// Built-in skins. `opencode` is the default and reproduces opencode's stock TUI palette.
public enum BuiltInSkins {
    public static let defaultID = "opencode"

    public static let all: [Skin] = [opencode, tokyonight, catppuccin, gruvbox, nord]

    public static let opencode = Skin(
        id: "opencode", name: "OpenCode", author: "MobileCode", isBuiltIn: true,
        dark: SkinPalette(
            background: "#0A0A0A", backgroundPanel: "#141414", backgroundElement: "#1E1E1E",
            text: "#EEEEEE", textMuted: "#808080",
            primary: "#FAB283", secondary: "#5C9CF5", accent: "#9D7CD8",
            success: "#7FD88F", warning: "#F5A742", error: "#E06C75", info: "#56B6C2",
            border: "#484848", borderActive: "#606060", borderSubtle: "#3C3C3C",
            diffAdded: "#4FD6BE", diffRemoved: "#C53B53", diffAddedBg: "#20303B", diffRemovedBg: "#37222C"),
        light: SkinPalette(
            background: "#FFFFFF", backgroundPanel: "#FAFAFA", backgroundElement: "#F5F5F5",
            text: "#1A1A1A", textMuted: "#8A8A8A",
            primary: "#3B7DD8", secondary: "#7B5BB6", accent: "#D68C27",
            success: "#3D9A57", warning: "#D68C27", error: "#D1383D", info: "#318795",
            border: "#B8B8B8", borderActive: "#A0A0A0", borderSubtle: "#D4D4D4",
            diffAdded: "#1E725C", diffRemoved: "#C53B53", diffAddedBg: "#D5E5D5", diffRemovedBg: "#F7D8DB"))

    public static let tokyonight = Skin(
        id: "tokyonight", name: "Tokyo Night", author: "MobileCode", isBuiltIn: true,
        dark: SkinPalette(
            background: "#1A1B26", backgroundPanel: "#1E2030", backgroundElement: "#222436",
            text: "#C8D3F5", textMuted: "#828BB8",
            primary: "#82AAFF", secondary: "#C099FF", accent: "#FF966C",
            success: "#C3E88D", warning: "#FFC777", error: "#FF757F", info: "#86E1FC",
            border: "#3B4261", borderActive: "#737AA2", borderSubtle: "#2F334D",
            diffAdded: "#4FD6BE", diffRemoved: "#C53B53", diffAddedBg: "#20303B", diffRemovedBg: "#37222C"),
        light: SkinPalette(
            background: "#E1E2E7", backgroundPanel: "#D5D6DB", backgroundElement: "#C8C9CE",
            text: "#3760BF", textMuted: "#6172B0",
            primary: "#2E7DE9", secondary: "#9854F1", accent: "#B15C00",
            success: "#587539", warning: "#8C6C3E", error: "#F52A65", info: "#007197",
            border: "#A8AECB", borderActive: "#8990B3", borderSubtle: "#C4C8DA",
            diffAdded: "#387068", diffRemoved: "#C47981", diffAddedBg: "#C5DCD3", diffRemovedBg: "#EBD0D4"))

    public static let catppuccin = Skin(
        id: "catppuccin", name: "Catppuccin", author: "MobileCode", isBuiltIn: true,
        dark: SkinPalette(
            background: "#1E1E2E", backgroundPanel: "#181825", backgroundElement: "#11111B",
            text: "#CDD6F4", textMuted: "#A6ADC8",
            primary: "#89B4FA", secondary: "#CBA6F7", accent: "#FAB387",
            success: "#A6E3A1", warning: "#F9E2AF", error: "#F38BA8", info: "#94E2D5",
            border: "#45475A", borderActive: "#6C7086", borderSubtle: "#313244",
            diffAdded: "#A6E3A1", diffRemoved: "#F38BA8", diffAddedBg: "#24312B", diffRemovedBg: "#3C2A32"),
        light: SkinPalette(
            background: "#EFF1F5", backgroundPanel: "#E6E9EF", backgroundElement: "#DCE0E8",
            text: "#4C4F69", textMuted: "#6C6F85",
            primary: "#1E66F5", secondary: "#8839EF", accent: "#FE640B",
            success: "#40A02B", warning: "#DF8E1D", error: "#D20F39", info: "#179299",
            border: "#BCC0CC", borderActive: "#9CA0B0", borderSubtle: "#CCD0DA",
            diffAdded: "#40A02B", diffRemoved: "#D20F39", diffAddedBg: "#D6EAD2", diffRemovedBg: "#F2D3DA"))

    public static let gruvbox = Skin(
        id: "gruvbox", name: "Gruvbox", author: "MobileCode", isBuiltIn: true,
        dark: SkinPalette(
            background: "#282828", backgroundPanel: "#32302F", backgroundElement: "#3C3836",
            text: "#EBDBB2", textMuted: "#928374",
            primary: "#83A598", secondary: "#D3869B", accent: "#FE8019",
            success: "#B8BB26", warning: "#FABD2F", error: "#FB4934", info: "#8EC07C",
            border: "#665C54", borderActive: "#7C6F64", borderSubtle: "#504945",
            diffAdded: "#B8BB26", diffRemoved: "#FB4934", diffAddedBg: "#32361A", diffRemovedBg: "#3C1F1E"),
        light: SkinPalette(
            background: "#FBF1C7", backgroundPanel: "#F2E5BC", backgroundElement: "#EBDBB2",
            text: "#3C3836", textMuted: "#7C6F64",
            primary: "#076678", secondary: "#8F3F71", accent: "#AF3A03",
            success: "#79740E", warning: "#B57614", error: "#9D0006", info: "#427B58",
            border: "#BDAE93", borderActive: "#A89984", borderSubtle: "#D5C4A1",
            diffAdded: "#79740E", diffRemoved: "#9D0006", diffAddedBg: "#E6E3B5", diffRemovedBg: "#F4D3C4"))

    public static let nord = Skin(
        id: "nord", name: "Nord", author: "MobileCode", isBuiltIn: true,
        dark: SkinPalette(
            background: "#2E3440", backgroundPanel: "#3B4252", backgroundElement: "#434C5E",
            text: "#ECEFF4", textMuted: "#8D96A8",
            primary: "#88C0D0", secondary: "#81A1C1", accent: "#8FBCBB",
            success: "#A3BE8C", warning: "#D08770", error: "#BF616A", info: "#5E81AC",
            border: "#4C566A", borderActive: "#616E88", borderSubtle: "#434C5E",
            diffAdded: "#A3BE8C", diffRemoved: "#BF616A", diffAddedBg: "#36423A", diffRemovedBg: "#45353D"),
        light: SkinPalette(
            background: "#ECEFF4", backgroundPanel: "#E5E9F0", backgroundElement: "#D8DEE9",
            text: "#2E3440", textMuted: "#4C566A",
            primary: "#5E81AC", secondary: "#81A1C1", accent: "#D08770",
            success: "#6B8E4E", warning: "#C0803A", error: "#BF616A", info: "#3E7A8C",
            border: "#C2CAD8", borderActive: "#A3ADC0", borderSubtle: "#D8DEE9",
            diffAdded: "#6B8E4E", diffRemoved: "#BF616A", diffAddedBg: "#DCE8D3", diffRemovedBg: "#F1D9DB"))
}
