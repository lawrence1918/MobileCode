import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Gallery

struct SkinGalleryView: View {
    @Environment(ThemeManager.self) private var themes
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    @State private var editing: Skin?
    @State private var importing = false
    @State private var exportDoc: SkinDocument?
    @State private var importError: String?

    private let columns = [GridItem(.adaptive(minimum: 220), spacing: 14)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker(theme.tr("明暗", "Appearance"), selection: Binding(get: { themes.appearance }, set: { themes.appearance = $0 })) {
                    ForEach(AppearanceMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)

                RuleHeader(title: "built-in")
                grid(themes.allSkins.filter(\.isBuiltIn))

                RuleHeader(title: "custom")
                if themes.customSkins.isEmpty {
                    Text(theme.tr("长按任意皮肤 → 复制并编辑，或导入 opencode 主题 JSON",
                                  "Long-press any skin to duplicate & edit, or import an opencode theme JSON"))
                        .font(theme.mono(0.8)).foregroundStyle(theme.muted)
                } else {
                    grid(themes.customSkins)
                }
            }
            .padding(16)
        }
        .background(theme.bg)
        .navigationTitle(theme.tr("皮肤", "Skins"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(theme.panel, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { importing = true } label: { Image(systemName: "square.and.arrow.down") }
                    .accessibilityLabel(theme.tr("导入皮肤", "Import Skin"))
                Button { editing = themes.duplicate(themes.currentSkin) } label: { Image(systemName: "plus") }
                    .accessibilityLabel(theme.tr("基于当前皮肤新建", "New Skin from Current"))
            }
            ToolbarItem(placement: .cancellationAction) {
                Button(theme.tr("完成", "Done")) { dismiss() }
            }
        }
        .sheet(item: $editing) { skin in
            Themed { SkinEditorView(original: skin) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                let skin = try themes.importSkin(from: data, suggestedName: url.deletingPathExtension().lastPathComponent)
                themes.selectedSkinID = skin.id
            } catch {
                importError = error.localizedDescription
            }
        }
        .fileExporter(isPresented: Binding(get: { exportDoc != nil }, set: { if !$0 { exportDoc = nil } }),
                      document: exportDoc, contentType: .json, defaultFilename: exportDoc?.filename) { _ in exportDoc = nil }
        .alert(theme.tr("导入失败", "Import Failed"), isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button(theme.tr("好", "OK")) { importError = nil }
        } message: { Text(importError ?? "") }
    }

    private func grid(_ skins: [Skin]) -> some View {
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(skins) { skin in
                SkinTile(skin: skin, selected: skin.id == themes.selectedSkinID)
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.25)) { themes.selectedSkinID = skin.id } }
                    .contextMenu {
                        if !skin.isBuiltIn {
                            Button { editing = skin } label: { Label(theme.tr("编辑", "Edit"), systemImage: "slider.horizontal.3") }
                        }
                        Button { editing = themes.duplicate(skin) } label: { Label(theme.tr("复制并编辑", "Duplicate & Edit"), systemImage: "plus.square.on.square") }
                        Button { exportDoc = SkinDocument(data: themes.exportNative(skin), filename: "\(skin.name).mobilecode-skin") } label: {
                            Label(theme.tr("导出 MobileCode 皮肤", "Export MobileCode Skin"), systemImage: "square.and.arrow.up")
                        }
                        Button { exportDoc = SkinDocument(data: themes.exportOpenCode(skin), filename: skin.name.lowercased().replacingOccurrences(of: " ", with: "-")) } label: {
                            Label(theme.tr("导出为 opencode 主题", "Export as opencode Theme"), systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                        if !skin.isBuiltIn {
                            Divider()
                            Button(role: .destructive) { themes.delete(skin) } label: { Label(theme.tr("删除", "Delete"), systemImage: "trash") }
                        }
                    }
            }
        }
    }
}

struct SkinDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    var filename: String

    init(data: Data, filename: String) {
        self.data = data
        self.filename = filename
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        filename = "skin"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct SkinTile: View {
    @Environment(\.theme) private var theme
    @Environment(ThemeManager.self) private var themes
    let skin: Skin
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SkinPreviewCard(skin: skin, scheme: theme.scheme, wallpaper: themes.wallpaper(for: skin), compact: true)
                .frame(height: 128)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? theme.primary : theme.borderSubtle, lineWidth: selected ? 2 : 1))
            HStack {
                Text(skin.name).font(theme.mono(0.88, weight: .semibold)).foregroundStyle(theme.text)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(theme.primary).font(.system(size: 12, weight: .bold)) }
            }
            SkinSwatch(skin: skin, scheme: theme.scheme).frame(height: 8)
        }
        .contentShape(Rectangle())
    }
}

struct SkinSwatch: View {
    let skin: Skin
    let scheme: ColorScheme
    var body: some View {
        let p = skin.palette(for: scheme)
        HStack(spacing: 0) {
            ForEach([p.background, p.backgroundElement, p.primary, p.secondary, p.accent, p.success, p.warning, p.error], id: \.self) { c in
                Rectangle().fill(c.color)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 2))
    }
}

/// Mini transcript rendered with an arbitrary skin — used by tiles and the live editor preview.
struct SkinPreviewCard: View {
    @Environment(\.theme) private var parentTheme
    let skin: Skin
    let scheme: ColorScheme
    var wallpaper: UIImage?
    var compact = false

    var body: some View {
        let t = Theme(skin: skin, scheme: scheme, wallpaper: wallpaper, language: parentTheme.language)
        ZStack(alignment: .topLeading) {
            ThemedBackground()
            VStack(alignment: .leading, spacing: compact ? 6 : 12) {
                UserBubble(text: compact ? t.tr("修复登录页闪烁", "Fix login flash") : t.tr("把主题解析挪到 index.html 里", "Move theme resolution into index.html"), provider: .claudeCode, date: nil)
                if !compact {
                    ToolLine(name: "edit", detail: "src/theme/ThemeProvider.tsx")
                }
                HStack(spacing: 6) {
                    Text(t.tr("已完成", "Done")).foregroundStyle(t.text)
                    Text("`npm run build`").foregroundStyle(t.primary).padding(.horizontal, 3).background(t.element)
                    Text("✓").foregroundStyle(t.success)
                }
                .font(t.prose(compact ? 0.75 : 0.9))
                VStack(alignment: .leading, spacing: 0) {
                    Text("+ document.documentElement.dataset.theme = mode")
                        .foregroundStyle(t.p.diffAdded.color).frame(maxWidth: .infinity, alignment: .leading).background(t.p.diffAddedBg.color)
                    Text("- if (saved) setMode(saved)")
                        .foregroundStyle(t.p.diffRemoved.color).frame(maxWidth: .infinity, alignment: .leading).background(t.p.diffRemovedBg.color)
                }
                .font(t.mono(compact ? 0.62 : 0.78))
                .lineLimit(1)
                if !compact {
                    HStack(spacing: 8) {
                        Chip(text: "claude", icon: "asterisk", color: t.accent)
                        Chip(text: "warning", color: t.warning)
                        Chip(text: "error", color: t.error)
                        Chip(text: "info", color: t.info)
                    }
                }
            }
            .padding(compact ? 8 : 14)
        }
        .environment(\.theme, t)
        .environment(\.colorScheme, scheme)
    }
}

// MARK: - Editor

struct SkinEditorView: View {
    @Environment(ThemeManager.self) private var themes
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    let original: Skin
    @State private var draft: Skin
    @State private var editingDark = true
    @State private var photo: PhotosPickerItem?

    init(original: Skin) {
        self.original = original
        _draft = State(initialValue: original)
    }

    private var paletteKey: WritableKeyPath<Skin, SkinPalette> { editingDark ? \.dark : \.light }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                SkinPreviewCard(skin: draft, scheme: editingDark ? .dark : .light, wallpaper: themes.wallpaper(for: draft))
                    .frame(height: 230)
                    .clipped()
                HRule()
                Form {
                    Section(theme.tr("基本", "General")) {
                        TextField(theme.tr("名称", "Name"), text: $draft.name).themedRow(theme)
                        TextField(theme.tr("作者", "Author"), text: Binding(get: { draft.author ?? "" }, set: { draft.author = $0.isEmpty ? nil : $0 }))
                            .themedRow(theme)
                    }

                    Section {
                        Picker(theme.tr("编辑变体", "Editing Variant"), selection: $editingDark) {
                            Text(theme.tr("深色", "Dark")).tag(true)
                            Text(theme.tr("浅色", "Light")).tag(false)
                        }
                        .pickerStyle(.segmented)
                        .themedRow(theme)
                        ForEach(SkinPalette.slots, id: \.key) { slot in
                            ColorSlotRow(label: theme.tr(slot.label, slot.enLabel), key: slot.key,
                                         color: Binding(get: { draft[keyPath: paletteKey][keyPath: slot.path] },
                                                        set: { draft[keyPath: paletteKey][keyPath: slot.path] = $0 }))
                                .themedRow(theme)
                        }
                        Button(editingDark ? theme.tr("用深色配色覆盖浅色", "Copy Dark Palette to Light") : theme.tr("用浅色配色覆盖深色", "Copy Light Palette to Dark")) {
                            if editingDark { draft.light = draft.dark } else { draft.dark = draft.light }
                        }
                        .themedRow(theme)
                    } header: {
                        Text(theme.tr("配色", "Palette"))
                    } footer: {
                        Text(theme.tr("槽位与 opencode 主题键一致，可直接导出到 ~/.config/opencode/themes/", "Slots match opencode theme keys and export directly to ~/.config/opencode/themes/"))
                    }

                    Section(theme.tr("字体", "Typography")) {
                        Picker(theme.tr("代码 / 界面", "Code / UI"), selection: $draft.typography.monoFamily) {
                            ForEach(SkinFontFamily.allCases) { Text($0.label).tag($0) }
                        }
                        .themedRow(theme)
                        Picker(theme.tr("正文", "Prose"), selection: $draft.typography.proseFamily) {
                            ForEach(SkinFontFamily.allCases) { Text($0.label).tag($0) }
                        }
                        .themedRow(theme)
                        if draft.typography.monoFamily == .custom || draft.typography.proseFamily == .custom {
                            TextField(theme.tr("PostScript 字体名，如 JetBrainsMono-Regular", "PostScript font name, e.g. JetBrainsMono-Regular"),
                                      text: Binding(get: { draft.typography.customFontName ?? "" }, set: { draft.typography.customFontName = $0 }))
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .themedRow(theme)
                        }
                        SliderRow(label: theme.tr("字号", "Font Size"), value: $draft.typography.baseSize, range: 11...20, step: 0.5).themedRow(theme)
                        SliderRow(label: theme.tr("行距", "Line Spacing"), value: $draft.typography.lineSpacing, range: 0...10, step: 1).themedRow(theme)
                    }

                    Section(theme.tr("形状", "Shape")) {
                        SliderRow(label: theme.tr("圆角", "Corner Radius"), value: $draft.shape.cornerRadius, range: 0...16, step: 1).themedRow(theme)
                        SliderRow(label: theme.tr("边框", "Border"), value: $draft.shape.borderWidth, range: 0...2, step: 0.5).themedRow(theme)
                        SliderRow(label: theme.tr("左侧色条", "Accent Bar"), value: $draft.shape.accentBarWidth, range: 0...6, step: 1).themedRow(theme)
                        Picker(theme.tr("密度", "Density"), selection: $draft.shape.density) {
                            ForEach(SkinDensity.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .themedRow(theme)
                    }

                    Section(theme.tr("壁纸", "Wallpaper")) {
                        PhotosPicker(selection: $photo, matching: .images) {
                            Label(draft.wallpaperFileName == nil ? theme.tr("选择图片", "Choose Image") : theme.tr("更换图片", "Change Image"), systemImage: "photo")
                        }
                        .themedRow(theme)
                        if draft.wallpaperFileName != nil {
                            SliderRow(label: theme.tr("不透明度", "Opacity"), value: Binding(get: { CGFloat(draft.wallpaperOpacity) }, set: { draft.wallpaperOpacity = Double($0) }),
                                      range: 0.03...0.6, step: 0.01, format: "%.2f")
                                .themedRow(theme)
                            Button(theme.tr("移除壁纸", "Remove Wallpaper"), role: .destructive) { themes.setWallpaper(nil, for: &draft) }
                                .themedRow(theme)
                        }
                    }
                }
                .themedForm(theme)
            }
            .navigationTitle(draft.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(theme.tr("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(theme.tr("保存", "Save")) {
                        themes.save(draft)
                        themes.selectedSkinID = draft.id
                        dismiss()
                    }
                    .disabled(draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        themes.setWallpaper(data, for: &draft)
                    }
                }
            }
        }
    }
}

private struct ColorSlotRow: View {
    @Environment(\.theme) private var theme
    let label: String
    let key: String
    @Binding var color: ThemeColor
    @State private var hexText = ""

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label).font(theme.mono(0.85))
                Text(key).font(theme.mono(0.68)).foregroundStyle(theme.muted)
            }
            Spacer()
            TextField("#RRGGBB", text: $hexText)
                .font(theme.mono(0.8))
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .frame(width: 96)
                .onSubmit { if let h = ThemeColor.normalize(hexText) { color = ThemeColor(h) } else { hexText = color.hex } }
            ColorPicker("", selection: Binding(get: { color.color }, set: { color = ThemeColor($0) }), supportsOpacity: true)
                .labelsHidden()
        }
        .onAppear { hexText = color.hex }
        .onChange(of: color) { _, c in hexText = c.hex }
    }
}

private struct SliderRow: View {
    @Environment(\.theme) private var theme
    let label: String
    @Binding var value: CGFloat
    let range: ClosedRange<CGFloat>
    let step: CGFloat
    var format = "%.1f"

    var body: some View {
        HStack {
            Text(label).frame(width: 72, alignment: .leading)
            Slider(value: $value, in: range, step: step)
            Text(String(format: format, Double(value))).font(theme.mono(0.78)).foregroundStyle(theme.muted).frame(width: 44, alignment: .trailing)
        }
    }
}
