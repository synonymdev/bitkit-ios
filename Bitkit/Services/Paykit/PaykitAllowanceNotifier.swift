import UIKit
import UserNotifications

/// What the notices need of iOS.
protocol PaykitNoticeCenter {
    func add(_ request: UNNotificationRequest) async throws
    func deliveredIds() async -> [String]
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: PaykitNoticeCenter {
    func deliveredIds() async -> [String] {
        await deliveredNotifications().map(\.request.identifier)
    }
}

/// What the user hears about an Allowance.
enum PaykitAllowanceEvent: Equatable {
    /// This wallet accepted the Allowances these contacts offered it.
    case offersAccepted(counterparties: [String])
    case paidAutomatically(counterparty: String, sats: UInt64)
    /// A request above the Allowance's limits is the user's to pay.
    case limitReached(counterparty: String, sats: UInt64)
}

/// Allowance outcomes reach the user as a notification banner when notifications are allowed in iOS and in Bitkit's settings, or as a
/// toast.
enum PaykitAllowanceNotifier {
    /// Not `paykit-allowance-`, whose notifications from Bitkit 3.2 are removed at launch.
    private static let idPrefix = "allowance-"

    /// `skipsWhileActive` posts nothing while the app is in the foreground, for an outcome whose request the app
    /// already shows in-app. Nothing is told once the identity it is for has left.
    @MainActor
    @discardableResult
    static func post(
        title: String,
        body: String,
        skipsWhileActive: Bool = false,
        isEnabled: Bool = UserDefaults.standard.bool(forKey: "enableNotifications"),
        authorization: @escaping () async -> UNAuthorizationStatus = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        },
        center: PaykitNoticeCenter = UNUserNotificationCenter.current(),
        fallback: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard shouldPost(skipsWhileActive: skipsWhileActive, isAppActive: UIApplication.shared.applicationState == .active)
        else { return nil }
        let removals = ToastWindowManager.paymentToastRemovals
        return Task {
            let status = isEnabled ? await authorization() : .denied
            guard ToastWindowManager.paymentToastRemovals == removals else { return }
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
                let id = idPrefix + UUID().uuidString
                try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                // `removeAll` can have looked before this one was there.
                if ToastWindowManager.paymentToastRemovals != removals {
                    center.removeDeliveredNotifications(withIdentifiers: [id])
                }
            } catch {
                guard ToastWindowManager.paymentToastRemovals == removals else { return }
                fallback()
            }
        }
    }

    /// Takes the notices away that iOS still shows, as the identity they are for is gone.
    @discardableResult
    static func removeAll(from center: PaykitNoticeCenter = UNUserNotificationCenter.current()) -> Task<Void, Never> {
        Task {
            let ids = await center.deliveredIds().filter { $0.hasPrefix(idPrefix) }
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    static func shouldPost(skipsWhileActive: Bool, isAppActive: Bool) -> Bool {
        !(skipsWhileActive && isAppActive)
    }
}
