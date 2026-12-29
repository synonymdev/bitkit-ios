import SwiftUI

/// The first payment of a subscription in Send. The swipe that subscribed approved it too, so it goes out by itself.
@Observable @MainActor
final class SubscriptionFirstPayment {
    let subscription: PaykitSubscription
    /// The request the user approved with it.
    private let request: PaykitIncomingRequest.ID
    /// False once the user has to look at its review, which then asks for a swipe as any other.
    private(set) var isAutomatic = true
    /// For a test, which can't swipe, to pay a route that otherwise gets a review of its own.
    @ObservationIgnored var standsForSwipe = false
    private var hasStarted = false

    init(_ subscription: PaykitSubscription, request: PaykitIncomingRequest.ID) {
        self.subscription = subscription
        self.request = request
    }

    /// Whether Send still pays the request approved. A link opened meanwhile puts its own payment there, which needs its review.
    func pays(_ context: ContactPaymentContext?) -> Bool {
        context?.incomingPaymentRequest?.id == request
    }

    /// Whether the payment that names `paysFor` is the one of the request approved.
    func isPaid(by paysFor: String?) -> Bool {
        paysFor == request.journalKey
    }

    /// Makes the payment, once. One that `canPay` says needs its review, or that threw, is left to the user.
    func pay(if canPay: Bool, _ payment: () async throws -> Void) async {
        guard isAutomatic, !hasStarted else { return }
        hasStarted = true
        guard canPay else { return leaveToUser() }
        do {
            try await payment()
        } catch {
            leaveToUser()
        }
    }

    func leaveToUser() {
        isAutomatic = false
    }

    /// A screen on which the user picks how to pay leaves the payment to them.
    func opened(_ route: SendRoute) {
        switch route {
        case .amount, .lnurlPayAmount, .utxoSelection, .feeRate, .feeCustom: leaveToUser()
        default: break
        }
    }
}

extension View {
    /// Keeps the review the user swiped on over this one while the first payment of its subscription goes out by itself.
    func covered(by payment: SubscriptionFirstPayment?, isPaying: Bool = true) -> some View {
        let covering = isPaying && payment?.isAutomatic == true ? payment : nil
        return accessibilityHidden(covering != nil)
            .overlay {
                if let covering {
                    SubscriptionReviewContent(
                        subscription: covering.subscription, now: Date(), isLoading: true, isSubmitted: true, onDetails: {}, onSubscribe: {}
                    )
                    .sheetBackground()
                }
            }
    }
}
