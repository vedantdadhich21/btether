import Foundation
import UserNotifications

/// Thin wrapper around UserNotifications so the app can post its own native
/// notifications (no Script Editor / osascript involved).
final class NotificationsBridge: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationsBridge()

    private let lock = NSLock()
    private var configured = false
    private var _authorized = false
    private var _resolved = false

    private override init() {
        super.init()
    }

    /// Safe access to the notification center. `UNUserNotificationCenter.current()`
    /// requires a bundled app with a bundle identifier; calling it from a bare
    /// command-line process can raise an Objective-C exception, so guard first.
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    var authorized: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _authorized
    }

    /// True once the system has answered the authorization request (granted or denied)
    /// so queued alerts should be drained instead of waiting forever.
    var resolved: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _resolved
    }

    /// Call once at launch. Requests alert/sound authorization and installs the
    /// delegate so banners also appear while btether is frontmost.
    func configure() {
        lock.lock()
        if configured {
            lock.unlock()
            return
        }
        configured = true
        lock.unlock()

        guard let center = center else {
            lock.lock(); _resolved = true; lock.unlock()
            return
        }
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            guard let self = self else { return }
            self.lock.lock()
            self._authorized = granted
            self._resolved = true
            self.lock.unlock()
        }
    }

    /// Post a native notification. Safe to call from any queue and when
    /// UserNotifications is unavailable (silently no-ops).
    func post(title: String, body: String, identifier: String = UUID().uuidString) {
        guard let center = center else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = UNMutableNotificationContent()
        content.title = trimmedTitle.isEmpty ? "btether" : trimmedTitle
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request) { _ in }
    }

    // MARK: UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DaemonModel.shared.showMainWindow(section: .notifications)
        completionHandler()
    }
}
