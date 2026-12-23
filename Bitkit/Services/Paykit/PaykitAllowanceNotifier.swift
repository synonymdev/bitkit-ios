import UIKit
import UserNotifications

/// What the user hears about an Allowance.
enum PaykitAllowanceEvent: Equatable {
    /// This wallet accepted the Allowances these contacts offered it.
    case offersAccepted(counterparties: [String])
    case paidAutomatically(counterparty: String, sats: UInt64)
    /// A request above the Allowance's limits is the user's to pay.
    case limitReached(counterparty: String, sats: UInt64)
}

/// Allowance outcomes reach the user as a notification banner when notifications are allowed, or as a toast.
enum PaykitAllowanceNotifier {
    /// `skipsWhileActive` posts nothing while the app is in the foreground, for an outcome whose request the app
    /// already shows in-app.
    @MainActor
    static func post(
        title: String,
        body: String,
        skipsWhileActive: Bool = false,
        fallback: @escaping @MainActor () -> Void
    ) {
        guard shouldPost(skipsWhileActive: skipsWhileActive, isAppActive: UIApplication.shared.applicationState == .active) else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                fallback()
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["bitkit_action": "paykit_allowance"]
            do {
                // Not under `paykit-allowance-`, whose notifications from Bitkit 3.2 are removed at launch.
                try await center.add(UNNotificationRequest(identifier: "allowance-\(UUID().uuidString)", content: content, trigger: nil))
            } catch {
                fallback()
            }
        }
    }

    static func shouldPost(skipsWhileActive: Bool, isAppActive: Bool) -> Bool {
        !(skipsWhileActive && isAppActive)
    }
}
