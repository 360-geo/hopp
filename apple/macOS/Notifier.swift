import UserNotifications

/// macOS notifications: a missed call, being alone in a call, a link put on
/// the clipboard. Asks for permission the first time one is sent.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    /// The user clicked a notification.
    var onOpen: (() -> Void)?

    override init() {
        super.init()
        center.delegate = self
    }

    /// Sends a notification; one with the same `id` replaces the last.
    func post(id: String = UUID().uuidString, title: String, body: String) {
        Task {
            switch await center.notificationSettings().authorizationStatus {
            case .authorized, .provisional:
                break
            case .notDetermined:
                guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            default:
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }

    /// Takes back notifications that no longer apply.
    func remove(ids: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    // Shown even while Hopp is in front: its panel isn't where you look.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run { self.onOpen?() }
    }
}
