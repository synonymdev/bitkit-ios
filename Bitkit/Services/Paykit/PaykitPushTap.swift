import Foundation
import Observation
import Paykit
import UserNotifications

/// Hold a tap through a cold launch or PIN unlock. Neither the APNs payload nor the extension decides what can be paid.
struct PaykitPushTap: Equatable, Sendable {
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
        /// How often what a tapped alert named is read, while that fails.
        private static let maxReads = 3

        var tap: PaykitPushTap? {
            didSet { failedReads = 0 }
        }

        @ObservationIgnored private var failedReads = 0

        /// Nothing opens by itself while a tap waits, so it ends once what its alert named couldn't be read a few times. Whether it ended.
        func readFailed() -> Bool {
            failedReads += 1
            guard failedReads >= Self.maxReads else { return false }
            tap = nil
            return true
        }

        /// Opens the review of the offer the tapped alert named, or tells `onEnded` that it no longer waits for an answer, or that it
        /// couldn't be read. The tap waits while `canOpen` doesn't hold.
        func openOffer(
            canOpen: () -> Bool, read: (PaykitPushSubject) async throws -> PaykitOpenOffers, open: (SubscriptionSheetItem.Route) -> Void,
            onEnded: (_ offer: PaykitPushSubject, _ isRead: Bool) -> Void
        ) async {
            guard let tap, canOpen() else { return }
            let offers = try? await read(tap.subject)
            guard self.tap == tap, canOpen() else { return }
            guard let offers else {
                if readFailed() {
                    onEnded(tap.subject, false)
                }
                return
            }
            self.tap = nil
            if let review = offers.review(of: tap.subject) {
                open(review)
            } else {
                onEnded(tap.subject, true)
            }
        }
    }
}

/// The contacts' offers that wait for the user's answer, as the app lists them.
struct PaykitOpenOffers {
    private let subscriptions: [PaykitSubscription]
    private let allowances: [PaykitAllowance]

    init(subscriptions: [PaykitSubscription], allowances: [PaykitAllowance], at date: Date = Date()) {
        self.subscriptions = subscriptions.filter { $0.isPayer && $0.isProposalVisible(at: date) }
        self.allowances = allowances.filter(\.opensReview)
    }

    /// Reads only the list that `offer` is in. No Allowance waits while they are off.
    static func read(for offer: PaykitPushSubject, areAllowancesEnabled: Bool = PaykitFeatureFlags.areAllowancesEnabled) async throws -> Self {
        switch offer {
        case .subscription: try await Self(subscriptions: PaykitWalletRequests.shared.incomingSubscriptions(), allowances: [])
        case .allowance where areAllowancesEnabled: try await Self(subscriptions: [], allowances: PaykitWalletAllowances.shared.allowances())
        case .request, .allowance: Self(subscriptions: [], allowances: [])
        }
    }

    /// Nil once it no longer waits.
    func review(of offer: PaykitPushSubject) -> SubscriptionSheetItem.Route? {
        switch offer {
        case .request: nil
        case let .subscription(id): subscriptions.first { $0.incomingRequest == id }.map { .review($0) }
        case let .allowance(record, _): allowances.first { $0.record == record }.map { .allowanceReview($0) }
        }
    }

    /// Takes the alerts of offers away that wait no more. The offers are read only while there is such an alert.
    static func clearSettled(of context: PaykitPushContext) async {
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        let offers = Set(delivered.compactMap { PaykitPushWake.subject(of: $0.request.content.userInfo, for: context.identity) }.filter(\.isOffer))
        var settled = Set<PaykitPushSubject>()
        for offer in offers {
            if let open = try? await read(for: offer), open.review(of: offer) == nil {
                settled.insert(offer)
            }
        }
        guard !settled.isEmpty else { return }
        await PaykitPushWake.clearSettled(settled, of: context)
    }
}
