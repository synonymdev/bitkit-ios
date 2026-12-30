import Foundation
import Observation
import Paykit
import UserNotifications

/// Hold a tap through a cold launch or PIN unlock. Neither the APNs payload nor the extension decides what can be paid.
struct PaykitPushTap: Equatable, Sendable {
    /// Each tap has its own, so a second one on the same alert is read again, for its own time.
    private let id = UUID()
    let subject: PaykitPushSubject
    let identity: String
    /// The installation whose alert it was. Nil for an alert the installation no longer knows, as once its request or offer ended, which
    /// then opens nothing.
    let appId: Data?

    init?(userInfo: [AnyHashable: Any], store: PaykitPushContext.Store = .live) {
        guard let identity = store.load()?.identity, let subject = PaykitPushWake.subject(of: userInfo, for: identity) else { return nil }
        self.subject = subject
        self.identity = identity
        appId = store.notified(subject, identity: identity)?.appId
    }

    /// A foreground refresh can run before the wallet has loaded. Only a known result ends a claimed shortcut.
    static func keepDelivered(
        _ info: [AnyHashable: Any], settled: Set<PaykitPushSubject>, store: PaykitPushContext.Store = .live
    ) -> Bool {
        guard let tap = PaykitPushTap(userInfo: info, store: store), tap.appId != nil else { return false }
        return !settled.contains(tap.subject)
    }

    func matches(_ context: PaykitPushContext?) -> Bool {
        context?.identity == identity && context?.appId == appId
    }

    /// Whether `route` is the review of the offer the alert named.
    func isOf(_ route: SubscriptionSheetItem.Route) -> Bool {
        switch (subject, route) {
        case let (.subscription(id), .review(subscription)): subscription.incomingRequest == id
        case let (.allowance(record, _), .allowanceReview(allowance)): allowance.record == record
        default: false
        }
    }

    @Observable @MainActor
    final class Pending {
        static let shared = Pending()

        var tap: PaykitPushTap? {
            didSet {
                limit?.cancel()
                limit = nil
            }
        }

        @ObservationIgnored private var limit: Task<Void, Never>?
        private let readLimit: Duration

        init(readLimit: Duration = .seconds(10)) {
            self.readLimit = readLimit
        }

        /// Nothing opens by itself while a tap waits. So it is let go once no read told within `readLimit` of the first one what became of
        /// what its alert named, and `onLetGo` has the rest open as usual. While `canOpen` doesn't hold then, as with the wallet closed, it
        /// waits on, and has the time again from the next read.
        func readBegins(canOpen: @escaping @MainActor () -> Bool, onLetGo: @escaping @MainActor () -> Void) {
            guard limit == nil, let tap else { return }
            limit = Task { [readLimit] in
                // Another tap can come just as the time is over.
                guard await (try? Task.sleep(for: readLimit)) != nil, self.tap == tap else { return }
                guard canOpen() else {
                    self.limit = nil
                    return
                }
                self.tap = nil
                onLetGo()
            }
        }

        /// Opens the review of the offer the tapped alert named, or tells `onEnded` that it no longer waits for an answer. The tap waits
        /// while `canOpen` doesn't hold, and for the next read while the offer can't be read or may only be missing.
        func openOffer(
            canOpen: @escaping @MainActor () -> Bool, read: (PaykitPushSubject) async throws -> PaykitOpenOffers,
            open: (SubscriptionSheetItem.Route) -> Void, onEnded: (PaykitPushSubject) -> Void, onLetGo: @escaping @MainActor () -> Void
        ) async {
            guard let tap, canOpen() else { return }
            readBegins(canOpen: canOpen, onLetGo: onLetGo)
            let offers = try? await read(tap.subject)
            guard self.tap == tap, canOpen(), let offers else { return }
            if let review = offers.review(of: tap.subject) {
                self.tap = nil
                open(review)
            } else if offers.hasEnded(tap.subject) {
                self.tap = nil
                onEnded(tap.subject)
            }
        }
    }
}

/// The contacts' offers that wait for the user's answer, as the wallet lists them now.
struct PaykitOpenOffers {
    private let subscriptions: [PaykitSubscription]
    private let allowances: [PaykitAllowance]
    /// All that are listed, whether they wait or not.
    private let listed: (subscriptions: Set<RequestId>, allowances: Set<Data>)
    /// Those of a blocked contact, which can wait again once the block ends.
    private let blocked: (subscriptions: Set<RequestId>, allowances: Set<Data>)
    /// Whether an offer that isn't here no longer waits, and isn't only missing.
    let isWhole: Bool
    /// Whether Allowances are left out as they are off, which says of none that it is over.
    private let leavesOutAllowances: Bool

    init(
        subscriptions: [PaykitSubscription], blocked: Set<RequestId> = [], allowances: [PaykitAllowance], isWhole: Bool = true,
        leavesOutAllowances: Bool = false, at date: Date = Date()
    ) {
        self.isWhole = isWhole
        self.leavesOutAllowances = leavesOutAllowances
        listed = (Set(subscriptions.compactMap(\.incomingRequest)).union(blocked), Set(allowances.map(\.record)))
        self.blocked = (blocked, Set(allowances.filter { $0.isBlocked && $0.isAnswerable }.map(\.record)))
        self.subscriptions = subscriptions.filter { $0.isPayer && $0.isProposalVisible(at: date) }
        self.allowances = allowances.filter(\.opensReview)
    }

    /// Reads only the list that `offer` is in, and throws while the wallet hasn't listed all. No Allowance waits while they are off, also
    /// where they were turned off during the read.
    static func read(
        for offer: PaykitPushSubject, areAllowancesEnabled: () -> Bool = { PaykitFeatureFlags.areAllowancesEnabled },
        allowances: () async throws -> PaykitShownList<PaykitAllowance> = { try await PaykitWalletAllowances.shared.allowancesNow() }
    ) async throws -> Self {
        switch offer {
        case .subscription:
            let (list, blocked) = try await PaykitWalletRequests.shared.incomingSubscriptionsNow()
            return try Self(subscriptions: list.listed(), blocked: blocked, allowances: [], isWhole: list.isWhole)
        case .allowance where areAllowancesEnabled():
            let list = try await allowances()
            guard areAllowancesEnabled() else { return Self(subscriptions: [], allowances: [], leavesOutAllowances: true) }
            return try Self(subscriptions: [], allowances: list.listed(), isWhole: list.isWhole)
        case .request, .allowance:
            return Self(subscriptions: [], allowances: [], leavesOutAllowances: true)
        }
    }

    /// Nil once it no longer waits, or while it is missing.
    func review(of offer: PaykitPushSubject) -> SubscriptionSheetItem.Route? {
        switch offer {
        case .request: nil
        case let .subscription(id): subscriptions.first { $0.incomingRequest == id }.map { .review($0) }
        case let .allowance(record, _): allowances.first { $0.record == record }.map { .allowanceReview($0) }
        }
    }

    /// Whether the offer waits no more. One that isn't listed can be missing, which only a whole list rules out.
    func hasEnded(_ offer: PaykitPushSubject) -> Bool {
        guard review(of: offer) == nil else { return false }
        return switch offer {
        case .request: isWhole
        case let .subscription(id): isWhole || listed.subscriptions.contains(id)
        case let .allowance(record, _): isWhole || listed.allowances.contains(record)
        }
    }

    private func isBlocked(_ offer: PaykitPushSubject) -> Bool {
        switch offer {
        case .request: false
        case let .subscription(id): blocked.subscriptions.contains(id)
        case let .allowance(record, _): blocked.allowances.contains(record)
        }
    }

    /// Takes the alerts of offers away that wait no more. The offers are read only while there is such an alert.
    static func clearSettled(of context: PaykitPushContext) async {
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        let offers = Set(delivered.compactMap { PaykitPushWake.subject(of: $0.request.content.userInfo, for: context.identity) }.filter(\.isOffer))
        let settled = await Self.settled(offers)
        await PaykitPushWake.clearSettled(settled.all, over: settled.over, of: context)
    }

    /// Those of the `offers` that wait no more, and which of them are over, so that no alert can name them again. A blocked contact's can
    /// wait again.
    static func settled(
        _ offers: Set<PaykitPushSubject>, read: (PaykitPushSubject) async throws -> Self = { try await PaykitOpenOffers.read(for: $0) }
    ) async -> (all: Set<PaykitPushSubject>, over: Set<PaykitPushSubject>) {
        var (all, over) = (Set<PaykitPushSubject>(), Set<PaykitPushSubject>())
        for offer in offers {
            guard let open = try? await read(offer), open.isWhole, open.review(of: offer) == nil else { continue }
            all.insert(offer)
            if !open.leavesOutAllowances, !open.isBlocked(offer) {
                over.insert(offer)
            }
        }
        return (all, over)
    }
}
