import Combine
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
    /// Those on their way. None is while its identity leaves.
    private static let open = OSAllocatedUnfairLock(initialState: (isLeaving: false, waiting: [UUID: CheckedContinuation<Bool, Never>]()))
    private let id = UUID()

    init(_ waiting: CheckedContinuation<Bool, Never>) {
        let isLeaving = Self.open.withLock { [id] open in
            open.waiting[id] = open.isLeaving ? nil : waiting
            return open.isLeaving
        }
        if isLeaving {
            waiting.resume(returning: false)
        }
    }

    deinit {
        end(isTold: false)
    }

    /// Whether nothing ended it yet.
    var isOnItsWay: Bool {
        Self.open.withLock { [id] in $0.waiting[id] != nil }
    }

    func end(isTold: Bool) {
        Self.open.withLock { [id] in $0.waiting.removeValue(forKey: id) }?.resume(returning: isTold)
    }

    /// Ends each as not told, also those that come until `walletClosed`, as the wallet that closes waits for them and iOS can take its
    /// time to answer.
    static func identityLeaves() {
        let waiting = open.withLock { open in
            defer { open = (true, [:]) }
            return Array(open.waiting.values)
        }
        for delivery in waiting {
            delivery.resume(returning: false)
        }
    }

    static func walletClosed() {
        open.withLock { $0.isLeaving = false }
    }

    static func == (one: PaykitNoticeDelivery, other: PaykitNoticeDelivery) -> Bool {
        one === other
    }
}

/// The messages about Allowances in the order they came, until the app can show them, one at a time. Each goes with the identity it is
/// for.
@MainActor
final class PaykitAllowanceMessage {
    private var waiting: [(removals: Int, show: @MainActor () -> Void)] = []
    /// The `paymentToastRemovals` as a payment couldn't be told, for whose identity alone the feed is read again.
    private var readDueAt: Int?
    /// Whether the app can show one, asked again as the message before it is gone, as the app can be locked by then.
    private var isVisible: @MainActor () -> Bool = { false }
    private let readFeed: @MainActor () -> Void
    /// Set with the first message, as SwiftUI makes another of these whenever it makes the view, and drops it.
    private var afterEach: AnyCancellable?

    /// A feed whose payment wasn't told pauses as after a read that failed.
    init(readFeed: @escaping @MainActor () -> Void = { PaykitWalletService.readFeedNow(alsoAfterFailure: true) }) {
        self.readFeed = readFeed
    }

    /// Shows a message at once or when the app next can. One with a `delivery` ends as not told instead of waiting, also behind another
    /// message, as the feed and a wallet that closes wait for its answer. Paykit names its payment again with a read of the feed, which
    /// `show` asks for.
    func tell(
        if isVisible: @autoclosure @escaping @MainActor () -> Bool, delivery: PaykitNoticeDelivery? = nil,
        _ show: @escaping @MainActor () -> Void
    ) {
        self.isVisible = isVisible
        if afterEach == nil {
            afterEach = ToastWindowManager.shared.becameFree.sink { [weak self] in self?.showNext() }
        }
        waiting.removeAll { $0.removals != ToastWindowManager.paymentToastRemovals }
        if let delivery, !isVisible() || !waiting.isEmpty || !ToastWindowManager.shared.canShowNow {
            readDueAt = ToastWindowManager.paymentToastRemovals
            delivery.end(isTold: false)
            return
        }
        waiting.append((ToastWindowManager.paymentToastRemovals, show))
        self.show(if: isVisible())
    }

    private func showNext() {
        show(if: isVisible())
    }

    /// Shows the next message, or else asks for the payment that couldn't be told. `isVisible` is false behind the PIN screen and while the
    /// app isn't in front, where nobody would read it.
    func show(if isVisible: Bool) {
        waiting.removeAll { $0.removals != ToastWindowManager.paymentToastRemovals }
        guard isVisible, ToastWindowManager.shared.canShowNow else { return }
        if !waiting.isEmpty {
            waiting.removeFirst().show()
        } else if readDueAt == ToastWindowManager.paymentToastRemovals {
            readDueAt = nil
            readFeed()
        }
    }
}

/// Allowance outcomes reach the user as a notification banner when notifications are allowed in iOS and in Bitkit's settings, or as a
/// toast.
enum PaykitAllowanceNotifier {
    /// Not `paykit-allowance-`, whose notifications from Bitkit 3.2 are removed at launch.
    private static let idPrefix = "allowance-"
    /// Distinct deterministic prefix for confirmed insufficient-balance notices; shares `idPrefix` for sign-out cleanup.
    static let insufficientBalanceIdPrefix = PaykitPushContext.insufficientBalanceIdPrefix
    /// A test seam.
    @MainActor static var center: PaykitNoticeCenter = UNUserNotificationCenter.current()
    /// How long anything waits for what iOS answers about notifications, as that can take its time.
    static let waitLimit: Duration = .seconds(3)
    @MainActor private static var tail: Task<Void, Never>?
    /// The last outcome asked for the identity signed in, which the next one waits for, whatever comes between.
    @MainActor private static var lastOutcome: Task<Void, Never>?
    /// The IDs of the notices asked for since the app started, in order.
    @MainActor private static var asked = [String]()
    /// How many of them came before the last removal, as their identity left; nil before the first one.
    @MainActor private static var removed: Int?
    /// Watermark for bulk insufficient-balance removal so an in-flight post withdraws instead of publishing.
    @MainActor private static var insufficientBalanceRemovedAll: Int?
    /// Per-request-key watermark for targeted removal so an in-flight post for that key withdraws instead of publishing.
    @MainActor private static var insufficientBalanceRemovedKey: [String: Int] = [:]
    /// Until when a sign-out waits for them to go: `waitLimit` from the first who asked, which can be the wallet that closes for it.
    @MainActor private(set) static var removalDeadline = ContinuousClock.now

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
        let (id, number) = (idPrefix + UUID().uuidString, asked.count)
        asked.append(id)
        // iOS can answer only once the identity left.
        let isWanted = { @MainActor in number >= removed ?? 0 && delivery?.isOnItsWay != false }
        return inOrder(isOutcome: true) {
            var isTold = false
            defer { delivery?.end(isTold: isTold) }
            let status = await authorization()
            guard isWanted() else { return }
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
            do {
                try await add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                isTold = isWanted()
                if !isTold {
                    withdraw(id)
                }
            } catch {
                guard isWanted() else { return }
                fallback()
                isTold = true
            }
        }
    }

    /// Posts a strictly informational notification for a still-open covered request when insufficient balance is
    /// confirmed. Respects iOS authorization and Bitkit's `enableNotifications` setting with no manual payment prompt,
    /// no payment actions, and no fallback toast. Returns whether the notification was scheduled.
    @MainActor
    static func postInsufficientBalance(
        requestKey: String,
        subjectText: String,
        identity: String?,
        isCurrent: @escaping @Sendable () -> Bool = { true },
        isStillShort: @escaping @Sendable () async -> Bool = { true },
        authorization: @escaping () async -> UNAuthorizationStatus = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        },
        notificationsEnabled: @escaping @MainActor () -> Bool = {
            UserDefaults.standard.bool(forKey: "enableNotifications")
        },
        add: @escaping @MainActor (UNNotificationRequest) async throws -> Void = { try await PaykitAllowanceNotifier.center.add($0) },
        withdraw: @escaping @MainActor (String) -> Void = { PaykitAllowanceNotifier.remove([$0]) }
    ) async -> Bool {
        guard isCurrent() else { return false }
        let id = insufficientBalanceIdPrefix + requestKey
        let number = asked.count
        asked.append(id)
        let isWanted = { @MainActor in
            isCurrent() && number >= (removed ?? 0)
                && number >= (insufficientBalanceRemovedAll ?? 0)
                && number >= (insufficientBalanceRemovedKey[requestKey] ?? 0)
        }
        var posted = false
        await inOrder(isOutcome: false) {
            let status = await authorization()
            guard isWanted(), status == .authorized || status == .provisional, notificationsEnabled() else { return }
            let content = UNMutableNotificationContent()
            content.title = t("subscriptions__allowance_insufficient_balance_title")
            content.body = t("subscriptions__allowance_insufficient_balance_description")
            content.sound = .default
            var info: [AnyHashable: Any] = [
                "bitkit_action": PaykitPushContext.insufficientBalanceAction,
                PaykitPushContext.insufficientBalanceRequestKey: subjectText,
            ]
            if let identity {
                info[PaykitPushContext.identityKey] = identity
            }
            content.userInfo = info
            // A deposit can have started while this waited. Bounded, as the node can take its time to answer.
            guard await withDeadline(waitLimit, isStillShort) == true, isWanted(), notificationsEnabled() else { return }
            do {
                try await add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
                if isWanted(), notificationsEnabled() {
                    posted = true
                } else {
                    withdraw(id)
                }
            } catch {
                if !isWanted() || !notificationsEnabled() {
                    withdraw(id)
                }
            }
        }.value
        return posted
    }

    /// The request keys of pending or delivered insufficient-balance notifications.
    @MainActor
    static func activeInsufficientBalanceKeys() async -> Set<String> {
        let ids = await center.pendingIds() + center.deliveredIds()
        return Set(ids.compactMap { id in
            guard id.hasPrefix(insufficientBalanceIdPrefix) else { return nil }
            return String(id.dropFirst(insufficientBalanceIdPrefix.count))
        })
    }

    /// Removes pending and delivered insufficient-balance notifications for `requestKeys` without touching other alerts.
    @MainActor
    @discardableResult
    static func removeInsufficientBalance(requestKeys: Set<String>) -> Task<Void, Never> {
        guard !requestKeys.isEmpty else { return Task {} }
        let watermark = asked.count
        for key in requestKeys {
            insufficientBalanceRemovedKey[key] = watermark
        }
        let ids = requestKeys.map { insufficientBalanceIdPrefix + $0 }
        return inOrder(isOutcome: false) {
            remove(ids)
        }
    }

    /// Removes all pending and delivered insufficient-balance notifications without touching other alerts.
    @MainActor
    @discardableResult
    static func removeAllInsufficientBalance() -> Task<Void, Never> {
        let watermark = asked.count
        insufficientBalanceRemovedAll = watermark
        return inOrder(isOutcome: false) {
            let active = await center.pendingIds() + center.deliveredIds()
            let later = Set(asked.dropFirst(watermark))
            let ids = active.filter { $0.hasPrefix(insufficientBalanceIdPrefix) && !later.contains($0) }
            if !ids.isEmpty {
                remove(ids)
            }
        }
    }

    /// Takes the notices away that iOS still shows or is about to, as the identity they are for is gone. Those asked for later stay, as
    /// they are for the next one.
    @MainActor
    @discardableResult
    static func removeAll() -> Task<Void, Never> {
        // The next identity's outcomes wait for none of these without a deadline.
        lastOutcome = nil
        if removed != asked.count {
            removed = asked.count
            removalDeadline = .now.advanced(by: waitLimit)
        }
        return inOrder(isOutcome: false) {
            // Those that show meanwhile are among the delivered ones, so these come last.
            let pending = await center.pendingIds()
            let delivered = await center.deliveredIds()
            let later = asked.dropFirst(removed ?? 0)
            remove((pending + delivered).filter { $0.hasPrefix(idPrefix) && !later.contains($0) })
        }
    }

    @MainActor
    static func remove(_ ids: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    /// Runs `step` after every one asked before it, so a removal takes a notice that is just being posted, and none of the next identity.
    /// Only consecutive payment outcomes must stay ordered without a deadline. An unanswered informational
    /// alert or removal can hold up an outcome for at most `waitLimit`.
    @MainActor
    private static func inOrder(isOutcome: Bool, _ step: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let (previous, outcome) = (tail, isOutcome ? lastOutcome : nil)
        let task = Task {
            await outcome?.value
            _ = await withDeadline(waitLimit) { await previous?.value }
            await step()
        }
        tail = task
        if isOutcome {
            lastOutcome = task
        }
        return task
    }

    static func shouldPost(skipsWhileActive: Bool, isAppActive: Bool) -> Bool {
        !(skipsWhileActive && isAppActive)
    }
}
