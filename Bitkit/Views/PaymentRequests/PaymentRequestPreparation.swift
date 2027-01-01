import SwiftUI

/// A request on its way into Send, which shows it at once and its review as soon as the ways to pay it are known.
@Observable @MainActor
final class PaymentRequestPreparation {
    private(set) var request: PaykitIncomingRequest?
    private(set) var resolvedRoute: SendRoute?
    /// A read-only review until dismissed. Funding the wallet does not start a new payment.
    private(set) var unfundedSource: WalletType?
    /// Whose wallet lists it. That one can be open before the identity is signed in.
    private let identity: String?
    /// The user's opening of the request, nil when it opened by itself.
    let openingId: PaymentRequestsModel.Opening.ID?
    /// Set for the first payment of a subscription, approved by the swipe that subscribed.
    let firstPayment: SubscriptionFirstPayment?
    var paymentContext: ContactPaymentContext?
    var isSuspendedForAppLock = false
    /// The user closed Send, not the app.
    var isClosedByUser = false

    init(
        request: PaykitIncomingRequest,
        identity: String?,
        openingId: PaymentRequestsModel.Opening.ID? = nil,
        firstPayment: SubscriptionFirstPayment? = nil
    ) {
        self.request = request
        self.identity = identity
        self.openingId = openingId
        self.firstPayment = firstPayment
    }

    /// Send shows it. One the user opened doesn't open by itself any more then, also when they close it before its ways to pay
    /// are known. One that opened by itself counts as shown with its review: until then it can turn out that it can't be paid yet.
    /// So does the first payment of a subscription, which the subscription's own review covers until then.
    func appeared(in shown: PaykitShownRequests = .keychain) {
        guard openingId != nil, firstPayment == nil, let request, let identity else { return }
        shown.markShown(request.id, identity: identity)
    }

    func visibleRequest(
        identity: String?,
        paymentContext: ContactPaymentContext?,
        now: Date = Date()
    ) -> PaykitIncomingRequest? {
        guard let request, matchesIdentity(identity), paymentContext == self.paymentContext, !request.isExpired(at: now) else { return nil }
        return request
    }

    /// Takes Send to pay the request, or returns why it can't: Send may still read another payment, which says nothing
    /// about this request.
    func claimSend(for context: ContactPaymentContext, app: AppViewModel) -> PaymentRequestObstacle? {
        guard !context.destinations.isEmpty else { return .unavailable }
        guard app.claimContactPaymentContext(context) else { return .refused }
        paymentContext = context
        return nil
    }

    func matchesIdentity(_ identity: String?) -> Bool {
        identity != nil && identity == self.identity
    }

    /// The PIN screen covers a read-only review. A scan in progress still ends as soon as the scene resigns active.
    func isCurrent(
        isSceneActive: Bool, isUnlocked: Bool, identity: String?, app: AppViewModel, sheets: SheetViewModel
    ) -> Bool {
        (isSceneActive && isUnlocked || unfundedSource != nil && (isUnlocked || isSuspendedForAppLock)) &&
            !app.showDrawer && ownsSheet(sheets) &&
            visibleRequest(identity: identity, paymentContext: app.contactPaymentContext) != nil
    }

    func showUnfundedRequest(_ source: WalletType, identity: String?, app: AppViewModel, sheets: SheetViewModel) -> Bool {
        guard !Task.isCancelled, unfundedSource == nil, ownsSheet(sheets), let paymentContext,
              let request = visibleRequest(identity: identity, paymentContext: app.contactPaymentContext),
              paymentContext.incomingPaymentRequest?.id == request.id, request.isPayable, !request.isPastExpiry,
              request.period == nil, firstPayment == nil, !app.paykitUsesUsdt else { return false }
        // A route or estimate begun before this review must not replace it or report a second refusal.
        app.paykitRoutingGeneration += 1
        resolvedRoute = nil
        unfundedSource = source
        return true
    }

    func clear() {
        request = nil
        unfundedSource = nil
        resolvedRoute = nil
        isSuspendedForAppLock = false
    }

    func dismiss(app: AppViewModel, wallet: WalletViewModel, speed: TransactionSpeed) {
        if isSuspendedForAppLock || unfundedSource != nil {
            releaseSend(app: app, wallet: wallet, speed: speed)
        }
        clear()
    }

    /// Gives Send back once this left it, also while Send still reads the payment. The server of an LNURL may never answer.
    func releaseSend(app: AppViewModel, wallet: WalletViewModel, speed: TransactionSpeed) {
        guard let paymentContext, app.ownsContactPaymentContext(paymentContext) else { return }
        app.discardContactPaymentPreparation(id: paymentContext.id)
        wallet.resetSendState(speed: speed)
    }

    func ownsSheet(_ sheets: SheetViewModel) -> Bool {
        sheets.activeSheetConfiguration?.id == .send &&
            (sheets.activeSheetConfiguration?.data as? SendConfig)?.preparation === self && !sheets.isReplacingSheet
    }

    func ownsResolvedContext(identity: String?, app: AppViewModel, sheets: SheetViewModel) -> Bool {
        guard resolvedRoute != nil, let request, let paymentContext else { return false }
        return matchesIdentity(identity) && ownsSheet(sheets) &&
            app.contactPaymentContext == paymentContext &&
            paymentContext.incomingPaymentRequest?.id == request.id
    }

    func suspendForAppLock(sheets: SheetViewModel) {
        guard resolvedRoute != nil || unfundedSource != nil, ownsSheet(sheets) else { return }
        isSuspendedForAppLock = true
    }

    func retainReviewOnAppLock(
        root: SendRoute,
        path: [SendRoute],
        isSubmittingPayment: Bool,
        isHardwarePayment: Bool,
        identity: String?,
        app: AppViewModel,
        sheets: SheetViewModel
    ) -> Bool {
        if unfundedSource != nil {
            return isSuspendedForAppLock && !isSubmittingPayment && !isHardwarePayment && ownsSheet(sheets) &&
                visibleRequest(identity: identity, paymentContext: app.contactPaymentContext) != nil
        }
        let route = path.last ?? root
        let reviewRoute = route == .pin ? path.dropLast().last ?? root : route
        guard isSuspendedForAppLock, reviewRoute == .confirm,
              !isSubmittingPayment, !isHardwarePayment, !app.paykitUsesUsdt,
              ownsResolvedContext(identity: identity, app: app, sheets: sheets)
        else { return false }
        // The lock can have closed a warning or the PIN of this payment.
        firstPayment?.leaveToUser()
        resolvedRoute = .confirm
        return true
    }

    func complete(
        route: SendRoute,
        identity: String?,
        app: AppViewModel,
        sheets: SheetViewModel
    ) -> Bool {
        guard !Task.isCancelled, unfundedSource == nil, ownsSheet(sheets), paymentContext != nil,
              visibleRequest(identity: identity, paymentContext: app.contactPaymentContext) != nil
        else { return false }
        firstPayment?.opened(route)
        resolvedRoute = route
        return true
    }
}
