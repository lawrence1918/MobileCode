import SwiftUI
import UIKit
import SwiftTerm

/// One long-lived VT100/xterm emulator (SwiftTerm) mirroring the guest's Channel-0 PTY.
///
/// The emulator is fed continuously — even while no terminal pane is on screen — so full-screen
/// TUIs (claude, codex, agy) keep a correct screen state. SwiftUI hosts re-parent the same
/// `TerminalView` instead of creating a new one.
@MainActor
final class GuestTerminal: NSObject, TerminalViewDelegate {
    let view: TerminalView
    /// Keyboard bytes typed into the emulator → guest PTY.
    var onSend: ((Data) -> Void)?
    /// Emulator grid changed → resize the guest PTY.
    var onResize: ((_ cols: Int, _ rows: Int) -> Void)?
    /// Link tapped in terminal output.
    var onOpenLink: ((URL) -> Void)?
    private var styleKey = ""
    var hosts: [WeakHost] = []

    override init() {
        view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
        super.init()
        view.terminalDelegate = self
        view.optionAsMetaKey = true
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        view.feed(byteArray: ArraySlice([UInt8](data)))
    }

    func feed(text: String) { view.feed(text: text) }

    func clear() {
        view.feed(text: "\u{1B}[H\u{1B}[2J\u{1B}[3J")
    }

    var grid: (cols: Int, rows: Int) {
        let t = view.getTerminal()
        return (t.cols, t.rows)
    }

    func apply(theme: Theme) {
        let size = max(10, (theme.skin.typography.baseSize * 0.86).rounded())
        let key = "\(theme.skin.typography.monoFamily)-\(size)-\(theme.p.background.color.description)-\(theme.p.text.color.description)"
        guard key != styleKey else { return }
        styleKey = key
        let font: UIFont
        switch theme.skin.typography.monoFamily {
        case .menlo: font = UIFont(name: "Menlo", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        case .courier: font = UIFont(name: "Courier New", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        case .custom:
            if let name = theme.skin.typography.customFontName, let f = UIFont(name: name, size: size) { font = f }
            else { font = .monospacedSystemFont(ofSize: size, weight: .regular) }
        default: font = .monospacedSystemFont(ofSize: size, weight: .regular)
        }
        view.font = font
        view.nativeBackgroundColor = UIColor(theme.bg)
        view.nativeForegroundColor = UIColor(theme.text)
        view.caretColor = UIColor(theme.primary)
        view.selectedTextBackgroundColor = UIColor(theme.primary).withAlphaComponent(0.35)
    }

    // MARK: TerminalViewDelegate

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        onResize?(newCols, newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        onSend?(Data(data))
    }
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            onOpenLink?(url)
        }
    }
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {
        if let s = String(data: content, encoding: .utf8) { UIPasteboard.general.string = s }
    }
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// Container that shows the shared emulator view. Several hosts may exist (pane, fullscreen cover,
/// compact dock); the most recently attached one that is on screen owns the view, and when it goes
/// away the view moves back to the previous host.
final class GuestTerminalHostView: UIView {
    weak var terminal: GuestTerminal?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let terminal else { return }
        if window != nil { terminal.attach(to: self) } else { terminal.detach(from: self) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for v in subviews where v.frame != bounds { v.frame = bounds }
    }
}

extension GuestTerminal {
    func attach(to host: GuestTerminalHostView) {
        hosts.removeAll { $0.value == nil || $0.value === host }
        hosts.append(WeakHost(value: host))
        if view.superview !== host {
            let wasFocused = view.isFirstResponder
            view.removeFromSuperview()
            view.frame = host.bounds
            host.addSubview(view)
            if wasFocused { _ = view.becomeFirstResponder() }
        }
    }

    func detach(from host: GuestTerminalHostView) {
        hosts.removeAll { $0.value == nil || $0.value === host }
        guard view.superview === host else { return }
        if let next = hosts.last(where: { $0.value?.window != nil })?.value {
            view.removeFromSuperview()
            view.frame = next.bounds
            next.addSubview(view)
        }
    }
}

struct WeakHost { weak var value: GuestTerminalHostView? }

struct GuestTerminalRepresentable: UIViewRepresentable {
    let terminal: GuestTerminal
    let theme: Theme

    func makeUIView(context: Context) -> GuestTerminalHostView {
        let host = GuestTerminalHostView()
        host.clipsToBounds = true
        host.terminal = terminal
        terminal.apply(theme: theme)
        return host
    }

    func updateUIView(_ host: GuestTerminalHostView, context: Context) {
        terminal.apply(theme: theme)
        host.backgroundColor = UIColor(theme.bg)
    }
}
