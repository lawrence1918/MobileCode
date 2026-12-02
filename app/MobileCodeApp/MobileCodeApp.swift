import SwiftUI
import AVFoundation
import UserNotifications
import MobileCodeUI
import MobileCodeCore

@main
struct MobileCodeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.makeDefault()
    @State private var themes = ThemeManager()

    var body: some Scene {
        WindowGroup {
            MobileCodeRootView(model: model, themes: themes)
                .onAppear { appDelegate.attach(model) }
                .onOpenURL { _ in
                    // mobilecode:// — returning from StikDebug; scenePhase(.active) re-checks CS_DEBUGGED.
                }
        }
    }
}

/// Wires system callbacks the engine depends on: audio interruptions/route changes (keep-alive) and notification actions (approvals).
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private weak var model: AppModel?
    private var observers: [NSObjectProtocol] = []

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    @MainActor func attach(_ model: AppModel) {
        guard self.model == nil else { return }
        self.model = model
        guard let engine = model.engine else { return }
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task {
                switch type {
                case .began: await engine.keepAliveManager.handleAudioInterruptionBegan()
                case .ended: await engine.keepAliveManager.handleAudioInterruptionEnded()
                @unknown default: break
                }
            }
        })

        // Recover AVAudioEngine when headphones disconnect or screen lock triggers a route switch.
        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { _ in
            Task { await engine.keepAliveManager.handleAudioRouteChanged() }
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { _ in
            Task { await engine.keepAliveManager.handleMediaServicesReset() }
        })

        // Lock in background assertions right when screen lock begins (before `.background` suspends).
        observers.append(nc.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { _ in
            var bgTaskID: UIBackgroundTaskIdentifier = .invalid
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "MobileCodeKeepAliveEngage") {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
            Task {
                await engine.handleWillResignActive()
                await MainActor.run {
                    if bgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskID)
                        bgTaskID = .invalid
                    }
                }
            }
        })
    }

    // Approve / deny straight from the lock-screen notification.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let requestID = info["approval_request_id"] as? String,
              let engine = await MainActor.run(body: { model?.engine }) else { return }
        switch response.actionIdentifier {
        case SystemNotificationService.approveActionID:
            _ = await engine.controlPlane.approvals.resolve(requestID: requestID, approved: true, reason: "Approved from notification")
        case SystemNotificationService.denyActionID:
            _ = await engine.controlPlane.approvals.resolve(requestID: requestID, approved: false, reason: "Denied from notification")
        default:
            break
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
