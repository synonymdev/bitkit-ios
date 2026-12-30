import os
import UIKit
import UserNotifications

/// What the notices need of iOS.
protocol PaykitNoticeCenter {
    func add(_ request: UNNotificationRequest) async throws
    func pendingIds() async -> [String]
    func deliveredIds() async -> [String]
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: PaykitNoticeCenter {
    func pendingIds() async -> [String] {
        await pendingNotificationRequests().map(\.identifier)
    }

    func deliveredIds() async -> [String] {
        await deliveredNotifications().map(\.request.identifier)
    }
}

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

/// The messages about Allowances in the order they came, until the app can show them, one at a time. Each goes with the identity it is
/// for.
struct PaykitAllowanceMessage {
    private var waiting: [(removals: Int, show: @MainActor () -> Void)] = []
    private var isReadDue = false

    /// Shows a message at once or when the app next can. One with a `delivery` ends as not told instead of waiting, also behind another
    /// message, as the feed and a wallet that closes wait for its answer. Paykit names its payment again with a read of the feed, which
    /// `show` asks for.
    @MainActor
    mutating func tell(if isVisible: Bool, delivery: PaykitNoticeDelivery? = nil, _ show: @escaping @MainActor () -> Void) {
        if let delivery, !isVisible || !waiting.isEmpty || !ToastWindowManager.shared.canShowNow {
            isReadDue = true
            delivery.end(isTold: false)
            return
        }
        wait(show)
        self.show(if: isVisible)
    }

    @MainActor
    mutating func wait(_ show: @escaping @MainActor () -> Void) {
        waiting.append((ToastWindowManager.paymentToastRemovals, show))
    }

    /// Shows the next message, or else asks for the payment that couldn't be told. The app calls it again once that message is gone, as it
    /// can be locked by then. `isVisible` is false behind the PIN screen and while the app isn't in front, where nobody would read it. A feed
    /// whose payment wasn't told pauses as after a read that failed.
    @MainActor
    mutating func show(if isVisible: Bool, readFeed: () -> Void = { PaykitWalletService.readFeedNow(alsoAfterFailure: true) }) {
        waiting.removeAll { $0.removals != ToastWindowManager.paymentToastRemovals }
        guard isVisible, ToastWindowManager.shared.canShowNow else { return }
        if !waiting.isEmpty {
            waiting.removeFirst().show()
        } else if isReadDue {
            isReadDue = false
            readFeed()
        }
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
    /// already shows in-app. Nothing is told once the identity it is for has left. A `fallback` that can't show its message now ends the
    /// `delivery` itself.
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
        add: @escaping @MainActor (UNNotificationRequest) async throws -> Void = { try await PaykitAllowanceNotifier.center.add($0) },
        withdraw: @escaping @MainActor (String) -> Void = { PaykitAllowanceNotifier.remove([$0]) },
        fallback: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard shouldPost(skipsWhileActive: skipsWhileActive, isAppActive: UIApplication.shared.applicationState == .active)
        else { return nil }
        let removals = ToastWindowManager.paymentToastRemovals
        return inOrder {
            var isTold = false
            defer { delivery?.end(isTold: isTold) }
            let status = await authorization()
            guard ToastWindowManager.paymentToastRemovals == removals else { return }
            // Bitkit's own setting last, as it can be turned off while iOS answers.
            guard status == .authorized || status == .provisional, UserDefaults.standard.bool(forKey: "enableNotifications") else {
                fallback()
                isTold = true
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["bitkit_action": "paykit_allowance"]
            let id = idPrefix + UUID().uuidString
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

    /// Takes the notices away that iOS still shows or is about to, as the identity they are for is gone.
    @MainActor
    @discardableResult
    static func removeAll() -> Task<Void, Never> {
        inOrder {
            // Those that show meanwhile are among the delivered ones, so these come last.
            let pending = await center.pendingIds()
            let delivered = await center.deliveredIds()
            remove((pending + delivered).filter { $0.hasPrefix(idPrefix) })
        }
    }

    @MainActor
    static func remove(_ ids: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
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
