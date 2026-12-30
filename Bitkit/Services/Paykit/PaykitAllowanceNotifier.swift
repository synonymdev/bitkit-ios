import os
import UIKit
import UserNotifications

/// What the user hears about an Allowance.
enum PaykitAllowanceEvent: Equatable {
    /// This wallet accepted the Allowances these contacts offered it.
    case offersAccepted(counterparties: [String])
    case paidAutomatically(counterparty: String, sats: UInt64, delivery: PaykitNoticeDelivery? = nil)
    /// A request above the Allowance's limits is the user's to pay.
    case limitReached(counterparty: String, sats: UInt64)
}

/// Tells the one who waits for it whether a notice got to the user. It didn't when it is let go on its way: no screen was there to take
/// it, or its identity left.
final class PaykitNoticeDelivery: Equatable, Sendable {
    private let waiting: OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>

    init(_ waiting: CheckedContinuation<Bool, Never>) {
        self.waiting = OSAllocatedUnfairLock(initialState: waiting)
    }

    deinit {
        end(isTold: false)
    }

    func end(isTold: Bool) {
        waiting.withLock { waiting in
            defer { waiting = nil }
            return waiting
        }?.resume(returning: isTold)
    }

    static func == (one: PaykitNoticeDelivery, other: PaykitNoticeDelivery) -> Bool {
        one === other
    }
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
        delivery: PaykitNoticeDelivery? = nil,
        authorization: @escaping () async -> UNAuthorizationStatus = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        },
        add: @escaping (UNNotificationRequest) async throws -> Void = { try await UNUserNotificationCenter.current().add($0) },
        withdraw: @escaping (String) -> Void = {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [$0])
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [$0])
        },
        fallback: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard shouldPost(skipsWhileActive: skipsWhileActive, isAppActive: UIApplication.shared.applicationState == .active)
        else { return nil }
        let removals = ToastWindowManager.paymentToastRemovals
        return Task {
            var isTold = false
            defer { delivery?.end(isTold: isTold) }
            let status = await authorization()
            guard ToastWindowManager.paymentToastRemovals == removals else { return }
            guard status == .authorized || status == .provisional else {
                fallback()
                isTold = true
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["bitkit_action": "paykit_allowance"]
            // Not under `paykit-allowance-`, whose notifications from Bitkit 3.2 are removed at launch.
            let id = "allowance-\(UUID().uuidString)"
            do {
                try await add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                isTold = ToastWindowManager.paymentToastRemovals == removals
                if !isTold {
                    withdraw(id)
                }
            } catch {
                guard ToastWindowManager.paymentToastRemovals == removals else { return }
                fallback()
                isTold = true
            }
        }
    }

    static func shouldPost(skipsWhileActive: Bool, isAppActive: Bool) -> Bool {
        !(skipsWhileActive && isAppActive)
    }
}
