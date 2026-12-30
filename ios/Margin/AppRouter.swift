import UIKit
import UserNotifications

/// Opens the screen a tapped reminder is about. The screen is only remembered here; RootView shows it, underneath the
/// lock if the app is locked, so a notification is never a way around it.
@MainActor final class AppRouter: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = AppRouter()
    nonisolated static let key = "screen"
    @Published var screen: ReminderPlan.Screen?

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let raw = response.notification.request.content.userInfo[Self.key] as? String, let screen = ReminderPlan.Screen(rawValue: raw) else { return }
        await MainActor.run { AppRouter.shared.screen = screen }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }
}

/// Only here to set the notification delegate before a tap on a reminder launches the app.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = AppRouter.shared
        return true
    }
}
