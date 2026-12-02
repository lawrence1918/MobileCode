import SwiftUI
import MobileCodeCore

/// Entry point for the app target: `MobileCodeRootView(model: .makeDefault(), themes: ThemeManager())`.
public struct MobileCodeRootView: View {
    @State private var model: AppModel
    @State private var themes: ThemeManager
    @Environment(\.scenePhase) private var scenePhase

    public init(model: AppModel, themes: ThemeManager) {
        _model = State(initialValue: model)
        _themes = State(initialValue: themes)
    }

    public var body: some View {
        ThemeHost(manager: themes) {
            ZStack {
                ThemedBackground()
                if model.boot == .ready {
                    WorkspaceView()
                        .transition(.opacity)
                } else {
                    BootView()
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .top) { BannerView() }
            .overlay(alignment: .bottom) { OpenURLPrompt() }
            .animation(.snappy, value: model.pendingOpenURL)
            .animation(.easeInOut(duration: 0.3), value: model.boot == .ready)
        }
        .environment(model)
        .environment(themes)
        .task { await model.start() }
        .onChange(of: scenePhase) { _, phase in model.handleScenePhase(phase) }
    }
}

/// Wraps sheet / cover content so it picks up the active skin and forced color scheme.
struct Themed<Content: View>: View {
    @Environment(ThemeManager.self) private var themes
    @ViewBuilder var content: Content
    var body: some View {
        ThemeHost(manager: themes) {
            ZStack {
                ThemedBackground()
                content
            }
        }
    }
}

struct BannerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        if let banner = model.banner {
            let color: Color = switch banner.kind {
            case .info: theme.info
            case .success: theme.success
            case .warning: theme.warning
            case .error: theme.error
            }
            HStack(alignment: .top, spacing: 8) {
                Text(">").foregroundStyle(color).fontWeight(.bold)
                Text(banner.text).foregroundStyle(theme.text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(theme.mono(0.88))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(theme.panel, in: RoundedRectangle(cornerRadius: theme.radius))
            .overlay(RoundedRectangle(cornerRadius: theme.radius).strokeBorder(color.opacity(0.6), lineWidth: theme.borderWidth))
            .leadingBar(color)
            .frame(maxWidth: 520)
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
            .onTapGesture { withAnimation { model.banner = nil } }
        }
    }
}

// MARK: - Boot

struct BootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Wordmark(scale: 1.1)
                .padding(.bottom, 8)
            Text("local debian · arm64 · on-device agents")
                .font(theme.mono(0.8))
                .foregroundStyle(theme.muted)
                .padding(.bottom, 28)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(model.bootLog.suffix(10).enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .top, spacing: 8) {
                        Text("·").foregroundStyle(theme.primary)
                        Text(line).foregroundStyle(theme.muted)
                    }
                }
                phaseLine
            }
            .font(theme.mono(0.82))
            .frame(maxWidth: 520, alignment: .leading)
            .tuiPanel()
            .padding(.horizontal, 20)

            actions
                .padding(.top, 20)
            Spacer()
            Text("v\(AppModel.version)\(model.isDemo ? " · demo" : "")")
                .font(theme.mono(0.75))
                .foregroundStyle(theme.muted)
                .padding(.bottom, 12)
        }
    }

    @ViewBuilder private var phaseLine: some View {
        HStack(spacing: 8) {
            switch model.boot {
            case .failed(let m):
                Text("✗").foregroundStyle(theme.error)
                Text(m).foregroundStyle(theme.error)
            case .needsJIT:
                Text("!").foregroundStyle(theme.warning)
                Text(theme.tr("需要通过 StikDebug 启用 JIT", "Enable JIT via StikDebug to continue")).foregroundStyle(theme.warning)
            case .awaitingJITReturn:
                ProgressView().controlSize(.mini)
                Text(theme.tr("等待从 StikDebug 返回…", "Waiting to return from StikDebug…")).foregroundStyle(theme.text)
            default:
                ProgressView().controlSize(.mini).tint(theme.primary)
                Text(label).foregroundStyle(theme.text)
            }
        }
    }

    private var label: String {
        switch model.boot {
        case .checkingJIT: return theme.tr("检查 CS_DEBUGGED…", "Checking CS_DEBUGGED…")
        case .preparingJIT: return theme.tr("准备 TXM JIT 区域…", "Preparing TXM JIT region…")
        case .booting: return theme.tr("启动 Debian 虚拟机…", "Booting Debian VM…")
        default: return theme.tr("初始化…", "Initializing…")
        }
    }

    @ViewBuilder private var actions: some View {
        switch model.boot {
        case .needsJIT(let url):
            VStack(spacing: 10) {
                Button(theme.tr("打开 StikDebug 启用 JIT", "Open StikDebug to Enable JIT")) { model.openStikDebug(url) }.buttonStyle(.tuiPrimary)
                Text(theme.tr("需配合 LocalDevVPN · 完成后返回本应用将自动继续", "Requires LocalDevVPN · Return to MobileCode to continue automatically"))
                    .font(theme.mono(0.75)).foregroundStyle(theme.muted)
                Button(theme.tr("不启动虚拟机，仅用 Native API", "Skip VM (Native API Only)")) { model.continueWithoutVM() }.buttonStyle(.tui)
            }
        case .failed:
            HStack(spacing: 10) {
                Button(theme.tr("重试", "Retry")) { Task { await model.start() } }.buttonStyle(.tuiPrimary)
                Button(theme.tr("跳过", "Skip")) { model.continueWithoutVM() }.buttonStyle(.tui)
            }
        default:
            EmptyView()
        }
    }
}
