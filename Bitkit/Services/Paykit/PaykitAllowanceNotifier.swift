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

/// The latest message about an Allowance, until the app can show it. It goes with the identity it is for.
struct PaykitAllowanceMessage {
    private var waiting: (removals: Int, show: @MainActor () -> Void)?

    @MainActor
    mutating func wait(_ show: @escaping @MainActor () -> Void) {
        waiting = (ToastWindowManager.paymentToastRemovals, show)
    }

    /// `isVisible` is false behind the PIN screen and while the app isn't in front, where nobody would read it.
    @MainActor
    mutating func show(if isVisible: Bool) {
        guard isVisible, let message = waiting else { return }
        waiting = nil
        guard ToastWindowManager.paymentToastRemovals == message.removals else { return }
        message.show()
    }
}

/// Allowance outcomes reach the user as a notification banner when notifications are allowed in iOS and in Bitkit's settings, or as a
/// toast.
enum PaykitAllowanceNotifier {
    /// Not `paykit-allowance-`, whose notifications from Bitkit 3.2 are removed at launch.
    private static let idPrefix = "allowance-"
    /// A test seam.
    @MainActor static var center: PaykitNoticeCenter = UNUserNotificationCenter.current()
    @MainActor private static var tail: Task<Void, Never>?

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
        let removals = ToastWindowManager.paymentToastRemovals
        return inOrder {
            let status = await authorization()
            guard ToastWindowManager.paymentToastRemovals == removals else { return }
            // Bitkit's own setting last, as it can be turned off while iOS answers.
            guard status == .authorized || status == .provisional, UserDefaults.standard.bool(forKey: "enableNotifications") else {
                fallback()
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["bitkit_action": "paykit_allowance"]
            do {
                try await center.add(UNNotificationRequest(identifier: idPrefix + UUID().uuidString, content: content, trigger: nil))
            } catch {
                guard ToastWindowManager.paymentToastRemovals == removals else { return }
                fallback()
            }
        }
    }

    /// Takes the notices away that iOS still shows, as the identity they are for is gone.
    @MainActor
    @discardableResult
    static func removeAll() -> Task<Void, Never> {
        inOrder {
            let ids = await center.deliveredIds().filter { $0.hasPrefix(idPrefix) }
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// Runs `step` after every one asked before it, so a removal takes a notice that is just being posted, and none of the next identity.
    @MainActor
    private static func inOrder(_ step: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task {
            await previous?.value
            await step()
        }
        tail = task
        return task
    }

    static func shouldPost(skipsWhileActive: Bool, isAppActive: Bool) -> Bool {
        !(skipsWhileActive && isAppActive)
    }
}
