import AppKit
import GliderState
import UserNotifications

/// Notifications for failures and decisions. Glider can ask during onboarding, in Settings or when a schedule is enabled.
@MainActor @Observable final class Notifications: NSObject, UNUserNotificationCenterDelegate {
    private(set) var status = PermissionStatus.open
    @ObservationIgnored var open: ((UUID) -> Void)?

    func start() {
        UNUserNotificationCenter.current().delegate = self
        Task { await refresh() }
    }

    func refresh() async {
        status = switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .open
        case .denied: .denied
        default: .allowed
        }
    }

    func ask() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            await refresh()
        }
    }

    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
    }

    func show(_ notice: Autopilot.Notice, about model: PresetModel) {
        let content = UNMutableNotificationContent()
        content.title = model.preset.name
        content.body = Texts.notice(notice, about: model)
        content.sound = .default
        content.userInfo = ["preset": model.id.uuidString]
        // A newer one for the same preset takes the place of the old one.
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: model.id.uuidString, content: content, trigger: nil))
    }

    /// Whoever looks at Glider sees it there.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await NSApp.isActive ? [] : [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = (response.notification.request.content.userInfo["preset"] as? String).flatMap(UUID.init) else { return }
        await clicked(id)
    }

    private func clicked(_ id: UUID) { open?(id) }
}
