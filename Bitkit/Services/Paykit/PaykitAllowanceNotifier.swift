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
    /// already shows in-app. Nothing is told once the identity it is for has left.
    @MainActor
    @discardableResult
    static func post(
        title: String,
        body: String,
        skipsWhileActive: Bool = false,
        authorization: @escaping () async -> UNAuthorizationStatus = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        },
        fallback: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard shouldPost(skipsWhileActive: skipsWhileActive, isAppActive: UIApplication.shared.applicationState == .active)
        else { return nil }
        let removals = ToastWindowManager.shared.paymentToastRemovals
        return Task {
            let status = await authorization()
            guard ToastWindowManager.shared.paymentToastRemovals == removals else { return }
            guard status == .authorized || status == .provisional else {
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
                try await UNUserNotificationCenter.current()
                    .add(UNNotificationRequest(identifier: "allowance-\(UUID().uuidString)", content: content, trigger: nil))
            } catch {
                guard ToastWindowManager.shared.paymentToastRemovals == removals else { return }
                fallback()
            }
        }
    }

    static func shouldPost(skipsWhileActive: Bool, isAppActive: Bool) -> Bool {
        !(skipsWhileActive && isAppActive)
    }
}
