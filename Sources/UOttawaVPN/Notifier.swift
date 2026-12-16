import Foundation
@preconcurrency import UserNotifications
import VPNCore

@MainActor
final class SystemNotifier: NSObject, Notifying, UNUserNotificationCenterDelegate {
    private static let expiryID = "session-expiry"

    // UNUserNotificationCenter traps when the process is not an app bundle (`swift run`).
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
    }

    func start() {
        center?.delegate = self
        // A warning left over from a previous run would be about a tunnel that no longer exists.
        cancelExpiryWarning()
    }

    func scheduleExpiryWarning(at date: Date) {
        guard let center, date > Date() else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "VPN session ends soon")
        content.body = String(localized: "Your uOttawa VPN session expires in less than 15 minutes.")
        content.sound = .default

        let fire = date.addingTimeInterval(-15 * 60)
        var trigger: UNNotificationTrigger?
        if fire.timeIntervalSinceNow > 5 {
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fire)
            trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
        }
        let request = UNNotificationRequest(identifier: Self.expiryID, content: content, trigger: trigger)
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }

    func cancelExpiryWarning() {
        center?.removePendingNotificationRequests(withIdentifiers: [Self.expiryID])
    }

    func notifyUnexpectedDrop() {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "VPN disconnected")
        content.body = String(localized: "The uOttawa VPN connection dropped unexpectedly.")
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(request)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
