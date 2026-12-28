import AppKit
import Foundation
import SpielCore
import UserNotifications

/// Every message the user must see goes through `post`. It is a macOS notification
/// when those are on, and Spiel's own small window (`NoticePanel`) when they are off,
/// not answered yet, or unavailable.
@MainActor
enum Notifier {
    struct Action: Sendable {
        let title: String
        let run: @MainActor () -> Void
    }

    private static let center = NotificationDelegate()
    private static let panel = NoticePanel()

    /// Call once, before launch finishes. Without a delegate macOS shows nothing for a
    /// notification that arrives while Spiel is the front app, as it is right after
    /// the Transcribe Audio File dialog.
    static func setUp() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = center
    }

    /// Ask once, at launch, so the permission dialog never competes with a message.
    nonisolated static func requestAuthorization() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            NSLog("Spiel: notification permission %@", granted ? "granted" : "denied")
        }
    }

    /// `action` is the button in the window, and what clicking the notification does.
    /// `solved` takes the window away by itself once it returns true.
    nonisolated static func post(title: String, body: String, action: Action? = nil,
                     solved: @escaping @MainActor () -> Bool = { false }) {
        Task { @MainActor in
            guard await route() == .notification else {
                panel.add(title: title, body: body, action: action, solved: solved)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let id = UUID().uuidString
            center.actions[id] = action
            do {
                try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
            } catch {
                center.actions[id] = nil
                panel.add(title: title, body: body, action: action, solved: solved)
            }
        }
    }

    private static func route() async -> NoticeRoute {
        // Straight out of .build there is no bundle identifier and the notification
        // centre throws.
        guard Bundle.main.bundleIdentifier != nil else { return .window }
        let s = await UNUserNotificationCenter.current().notificationSettings()
        return .pick(authorized: s.authorizationStatus == .authorized || s.authorizationStatus == .provisional,
                     alertsShown: s.alertSetting == .enabled && s.alertStyle != .none)
    }
}

@MainActor
private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    var actions: [String: Notifier.Action] = [:]

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let id = response.notification.request.identifier
        Task { @MainActor in self.actions.removeValue(forKey: id)?.run() }
        done()
    }
}
