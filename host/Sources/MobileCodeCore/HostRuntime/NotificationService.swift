import Foundation

#if canImport(UserNotifications)
import UserNotifications
#endif

public enum RecallNotificationKind: String, Sendable {
    case taskCompleted
    case taskFailed
    case approvalRequired
    case memoryWarning
}

public struct RecallNotificationPayload: Equatable, Sendable {
    public let id: String
    public let kind: RecallNotificationKind
    public let title: String
    public let body: String
    public let sessionID: String?
    public let approvalRequestID: String?

    public init(
        id: String = UUID().uuidString,
        kind: RecallNotificationKind,
        title: String,
        body: String,
        sessionID: String? = nil,
        approvalRequestID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.body = body
        self.sessionID = sessionID
        self.approvalRequestID = approvalRequestID
    }
}

/// Abstraction over `UNUserNotificationCenter` to recall users from background when a long build
/// completes or a high-risk Agent command requires approval.
public protocol LocalNotificationDispatcher: Sendable {
    func requestAuthorization() async -> Bool
    func dispatch(_ payload: RecallNotificationPayload) async
}

public final class SystemNotificationService: LocalNotificationDispatcher {
    public static let approvalCategoryID = "MOBILECODE_APPROVAL_CATEGORY"
    public static let approveActionID = "MOBILECODE_ACTION_APPROVE"
    public static let denyActionID = "MOBILECODE_ACTION_DENY"

    public init() {}

    public func requestAuthorization() async -> Bool {
#if canImport(UserNotifications) && os(iOS)
        let center = UNUserNotificationCenter.current()
        registerCategories(on: center)
        return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
#else
        return true
#endif
    }

    public func dispatch(_ payload: RecallNotificationPayload) async {
#if canImport(UserNotifications) && os(iOS)
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.sound = .default

        var userInfo: [AnyHashable: Any] = ["kind": payload.kind.rawValue]
        if let sid = payload.sessionID { userInfo["session_id"] = sid }
        if let rid = payload.approvalRequestID {
            userInfo["approval_request_id"] = rid
            content.categoryIdentifier = Self.approvalCategoryID
        }
        content.userInfo = userInfo

        let request = UNNotificationRequest(identifier: payload.id, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
#else
        _ = payload
#endif
    }

#if canImport(UserNotifications) && os(iOS)
    private func registerCategories(on center: UNUserNotificationCenter) {
        let approve = UNNotificationAction(
            identifier: Self.approveActionID,
            title: "Approve",
            options: [.authenticationRequired]
        )
        let deny = UNNotificationAction(
            identifier: Self.denyActionID,
            title: "Deny",
            options: [.destructive]
        )
        let category = UNNotificationCategory(
            identifier: Self.approvalCategoryID,
            actions: [approve, deny],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }
#endif
}
