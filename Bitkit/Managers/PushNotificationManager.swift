import Foundation
import SwiftUI

final class PushNotificationManager: ObservableObject {
    static let shared = PushNotificationManager()
    @Published var deviceToken: String? = nil
    @Published var authorizationStatus: UNAuthorizationStatus = .notDetermined

    private init() {}

    /// Without the test relay, existing installations register with APNs on system permission alone.
    static func shouldRegister(authorized: Bool, enabled: Bool, relayEnabled: Bool) -> Bool {
        authorized && (!relayEnabled || enabled)
    }

    @MainActor
    static func registerIfEnabled(authorized: Bool) {
        guard shouldRegister(
            authorized: authorized, enabled: SettingsViewModel.shared.enableNotifications, relayEnabled: Env.paykitPushRelayOrigin != nil
        ) else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func requestPermission(enableOnGrant: Bool) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
            if granted {
                Logger.debug("Push notification permission granted, requesting device token")
                DispatchQueue.main.async {
                    if enableOnGrant, Env.paykitPushRelayOrigin != nil {
                        SettingsViewModel.shared.enableNotifications = true
                    }
                    Self.registerIfEnabled(authorized: true)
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
                await MainActor.run {
                    if Env.paykitPushRelayOrigin != nil {
                        SettingsViewModel.shared.enableNotifications = true
                    }
                    Self.registerIfEnabled(authorized: true)
                }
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
