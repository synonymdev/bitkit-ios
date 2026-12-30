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
        var tap: PaykitPushTap?

        /// Opens the review of the offer the tapped alert named, or tells `onEnded` that it no longer waits for an answer. The tap waits
        /// while `canOpen` doesn't hold or the offers can't be read.
        func openOffer(
            canOpen: () -> Bool, read: () async throws -> PaykitOpenOffers, open: (SubscriptionSheetItem.Route) -> Void,
            onEnded: (PaykitPushSubject) -> Void
        ) async {
            guard let tap, canOpen(), let offers = try? await read(), self.tap == tap, canOpen() else { return }
            self.tap = nil
            if let review = offers.review(of: tap.subject) {
                open(review)
            } else {
                onEnded(tap.subject)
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
        self.allowances = allowances.filter { $0.isAnswerable && $0.isAllower }
    }

    static func read() async throws -> Self {
        try await Self(subscriptions: PaykitWalletRequests.shared.subscriptions(), allowances: PaykitWalletAllowances.shared.allowances())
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
    static func clearSettled(of context: PaykitPushContext, read: () async throws -> Self = PaykitOpenOffers.read) async {
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        let offers = Set(delivered.compactMap { PaykitPushWake.subject(of: $0.request.content.userInfo, for: context.identity) }.filter(\.isOffer))
        guard !offers.isEmpty, let open = try? await read() else { return }
        await PaykitPushWake.clearSettled(offers.filter { open.review(of: $0) == nil }, of: context)
    }
}
