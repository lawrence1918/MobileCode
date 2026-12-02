import SwiftUI
import WebKit
import MobileCodeCore

/// Renders any media item; shared by the right-half pane and the fullscreen cover.
struct MediaContentView: View {
    let item: MediaItem
    var body: some View {
        switch item.kind {
        case .webPreview(let url, let html): WebPreviewView(url: url, demoHTML: html)
        case .diff(let files): DiffView(files: files)
        case .image(let url): ImageMediaView(url: url)
        case .terminal: TerminalMediaView()
        case .textFile(let url): TextFileView(url: url)
        }
    }
}

// MARK: - Web preview

struct WebPreviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let url: URL
    let demoHTML: String?
    @State private var controller = WebController()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                IconButton(system: "chevron.left", label: theme.tr("后退", "Back")) { controller.webView?.goBack() }
                    .disabled(!controller.canGoBack)
                IconButton(system: "arrow.clockwise", label: theme.tr("刷新", "Reload")) { controller.reload(url: url, html: demoHTML) }
                Text(controller.currentURL?.absoluteString ?? url.absoluteString)
                    .font(theme.mono(0.78))
                    .foregroundStyle(theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.element, in: RoundedRectangle(cornerRadius: theme.radius))
                if controller.isLoading { ProgressView().controlSize(.mini).padding(.horizontal, 6) }
                Link(destination: url) {
                    Image(systemName: "safari").frame(width: 34, height: 34).foregroundStyle(theme.text.opacity(0.85))
                }
                .accessibilityLabel(theme.tr("在 Safari 中打开", "Open in Safari"))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(theme.panel)
            HRule()
            if model.media.webViewsSuspended {
                VStack(spacing: 12) {
                    Text(theme.tr("预览已释放以降低后台内存占用", "Preview suspended to reduce background memory")).font(theme.mono(0.85)).foregroundStyle(theme.muted)
                    Button(theme.tr("重新加载", "Reload")) { model.media.webViewsSuspended = false }.buttonStyle(.tui)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WebViewRepresentable(url: url, demoHTML: demoHTML, controller: controller)
            }
        }
    }
}

@Observable
final class WebController: NSObject, WKNavigationDelegate {
    weak var webView: WKWebView?
    var canGoBack = false
    var isLoading = false
    var currentURL: URL?

    func reload(url: URL, html: String?) {
        if let html { webView?.loadHTMLString(html, baseURL: url) } else if webView?.url == nil { webView?.load(URLRequest(url: url)) } else { webView?.reload() }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { sync(webView) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { sync(webView) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { sync(webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { sync(webView) }

    private func sync(_ w: WKWebView) {
        canGoBack = w.canGoBack
        isLoading = w.isLoading
        currentURL = w.url
    }
}

private struct WebViewRepresentable: UIViewRepresentable {
    let url: URL
    let demoHTML: String?
    let controller: WebController

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = controller
        web.isInspectable = true
        web.allowsBackForwardNavigationGestures = true
        web.isOpaque = false
        web.backgroundColor = .clear
        controller.webView = web
        controller.reload(url: url, html: demoHTML)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: ()) {
        uiView.stopLoading()
        uiView.navigationDelegate = nil
    }
}

// MARK: - Diff

struct DiffView: View {
    @Environment(\.theme) private var theme
    let files: [FileDiff]
    @State private var collapsed: Set<String> = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                summary
                ForEach(files) { file in
                    Section {
                        if !collapsed.contains(file.id) {
                            ForEach(file.hunks) { hunk in HunkView(hunk: hunk) }
                        }
                    } header: {
                        fileHeader(file)
                    }
                }
            }
        }
        .background(theme.bg)
    }

    private var summary: some View {
        HStack(spacing: 10) {
            Text(verbatim: "\(files.count) files").foregroundStyle(theme.text)
            Text(verbatim: "+\(files.reduce(0) { $0 + $1.additions })").foregroundStyle(theme.p.diffAdded.color)
            Text(verbatim: "−\(files.reduce(0) { $0 + $1.deletions })").foregroundStyle(theme.p.diffRemoved.color)
            Spacer()
        }
        .font(theme.mono(0.82, weight: .semibold))
        .padding(12)
    }

    private func fileHeader(_ file: FileDiff) -> some View {
        let (letter, color): (String, Color) = switch file.status {
        case .added: ("A", theme.success)
        case .deleted: ("D", theme.error)
        case .renamed: ("R", theme.info)
        case .modified: ("M", theme.warning)
        }
        return Button {
            withAnimation(.snappy) {
                if collapsed.contains(file.id) { collapsed.remove(file.id) } else { collapsed.insert(file.id) }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: collapsed.contains(file.id) ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .bold)).foregroundStyle(theme.muted)
                Text(letter).foregroundStyle(color).fontWeight(.bold)
                Text(file.displayPath).foregroundStyle(theme.text).lineLimit(1).truncationMode(.head)
                Spacer()
                Text(verbatim: "+\(file.additions)").foregroundStyle(theme.p.diffAdded.color)
                Text(verbatim: "−\(file.deletions)").foregroundStyle(theme.p.diffRemoved.color)
            }
            .font(theme.mono(0.82))
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(theme.panel)
            .overlay(alignment: .bottom) { HRule() }
        }
        .buttonStyle(.plain)
    }
}

private struct HunkView: View {
    @Environment(\.theme) private var theme
    let hunk: DiffHunk

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(hunk.header)
                .font(theme.mono(0.75))
                .foregroundStyle(theme.info)
                .padding(.horizontal, 12).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.element.opacity(0.6))
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(hunk.lines) { line in DiffLineRow(line: line) }
                }
            }
        }
    }
}

private struct DiffLineRow: View {
    @Environment(\.theme) private var theme
    let line: DiffLine

    var body: some View {
        let (sign, fg, bg): (String, Color, Color) = switch line.kind {
        case .addition: ("+", theme.p.diffAdded.color, theme.p.diffAddedBg.color)
        case .deletion: ("-", theme.p.diffRemoved.color, theme.p.diffRemovedBg.color)
        case .context: (" ", theme.text.opacity(0.8), .clear)
        }
        HStack(spacing: 0) {
            Text(line.oldLineNumber.map(String.init) ?? "").frame(width: 34, alignment: .trailing)
            Text(line.newLineNumber.map(String.init) ?? "").frame(width: 34, alignment: .trailing)
            Text(sign).foregroundStyle(fg).frame(width: 18)
            Text(line.content.isEmpty ? " " : line.content).foregroundStyle(fg).fixedSize()
                .padding(.trailing, 12)
        }
        .font(theme.mono(0.8))
        .foregroundStyle(theme.muted)
        .padding(.vertical, 1)
        .frame(minWidth: 0, alignment: .leading)
        .background(bg)
    }
}

// MARK: - Image

struct ImageMediaView: View {
    @Environment(\.theme) private var theme
    let url: URL
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            if let img = UIImage(contentsOfFile: url.path) {
                ScrollView([.horizontal, .vertical], showsIndicators: false) {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width * scale, height: geo.size.height * scale)
                }
                .gesture(MagnifyGesture()
                    .onChanged { scale = min(6, max(1, lastScale * $0.magnification)) }
                    .onEnded { _ in lastScale = scale })
                .onTapGesture(count: 2) {
                    withAnimation(.snappy) { scale = scale > 1 ? 1 : 2.5; lastScale = scale }
                }
            } else {
                Text(verbatim: theme.tr("无法读取图片 \(url.lastPathComponent)", "Unable to load image \(url.lastPathComponent)")).font(theme.mono(0.85)).foregroundStyle(theme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(theme.bg)
    }
}

// MARK: - Terminal

struct TerminalMediaView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            GuestTerminalRepresentable(terminal: model.guestTerminal, theme: theme)
                .background(theme.bg)
            HRule()
            keyRow
        }
    }

    private var keyRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    let v = model.guestTerminal.view
                    if v.isFirstResponder { _ = v.resignFirstResponder() } else { _ = v.becomeFirstResponder() }
                } label: { Image(systemName: "keyboard") }
                .buttonStyle(.tui)
                .accessibilityLabel(theme.tr("键盘", "Keyboard"))
                key("esc", "\u{1B}")
                key("tab", "\t")
                key("^C", "\u{03}")
                key("^D", "\u{04}")
                key("↑", "\u{1B}[A")
                key("↓", "\u{1B}[B")
                key("←", "\u{1B}[D")
                key("→", "\u{1B}[C")
                key("⏎", "\r")
                Button(theme.tr("粘贴", "Paste")) {
                    if let s = UIPasteboard.general.string { model.sendTerminalInput(s) }
                }
                .buttonStyle(.tui)
                Button(theme.tr("清屏", "Clear")) {
                    model.guestTerminal.clear()
                    model.terminal.clear()
                }
                .buttonStyle(.tui)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .background(theme.panel)
    }

    private func key(_ label: String, _ seq: String) -> some View {
        Button(label) { model.sendTerminalInput(seq) }.buttonStyle(.tui)
    }
}

// MARK: - Text file

struct TextFileView: View {
    @Environment(\.theme) private var theme
    let url: URL
    var body: some View {
        let lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? theme.tr("无法读取文件", "Unable to read file")).components(separatedBy: "\n")
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                    HStack(spacing: 10) {
                        Text(verbatim: "\(i + 1)").foregroundStyle(theme.muted).frame(width: 36, alignment: .trailing)
                        Text(l.isEmpty ? " " : l).foregroundStyle(theme.text).fixedSize()
                    }
                    .font(theme.mono(0.8))
                }
            }
            .padding(10)
        }
        .background(theme.bg)
    }
}
