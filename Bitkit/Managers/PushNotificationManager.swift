import Foundation
import SwiftUI

final class PushNotificationManager: ObservableObject {
    static let shared = PushNotificationManager()
    @Published var deviceToken: String? = nil
    @Published var authorizationStatus: UNAuthorizationStatus = .notDetermined

    private init() {}

    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
            if granted {
                Logger.debug("Push notification permission granted, requesting device token")
                DispatchQueue.main.async {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            } else if let error {
                Logger.error("Push notification permission denied: \(error)")
            } else {
                Logger.debug("Push notification permission denied by user")
            }
            // Wake registration waits on this status, so a first grant registers without another trip to the foreground.
            self.updateNotificationPermission()
        }
    }

    /// Asks for notification permission once, where a feature needs it; an earlier answer is kept.
    func requestPermissionIfUndecided() {
        Task { await decidePermission() }
    }

    /// As `requestPermissionIfUndecided`, and returns once the user answered: the app isn't in front while iOS asks.
    func decidePermission() async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        do {
            if try await center.requestAuthorization(options: [.alert, .badge, .sound]) {
                await UIApplication.shared.registerForRemoteNotifications()
            }
        } catch {
            Logger.error("Notification permission request failed: \(error)")
        }
        updateNotificationPermission()
    }

    func updateNotificationPermission() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                self.authorizationStatus = settings.authorizationStatus
            }
        }
    }

    func updateDeviceToken(_ token: String) {
        DispatchQueue.main.async {
            self.deviceToken = token
        }

        Logger.debug("✅ Received device token")
    }

    func unregister() {
        // Unregister from remote notifications
        UIApplication.shared.unregisterForRemoteNotifications()
    }

    func handleNotification(_ userInfo: [AnyHashable: Any]) {
        Logger.debug("📩 Notification received: \(userInfo)")
    }
}
