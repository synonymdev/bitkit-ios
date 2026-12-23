import SwiftUI

/// A request on its way into Send, which shows it at once and its review as soon as the ways to pay it are known.
@Observable @MainActor
final class PaymentRequestPreparation {
    private(set) var request: PaykitIncomingRequest?
    private(set) var resolvedRoute: SendRoute?
    private let session: PubkyProfileManager.SignedInSession?
    /// The user's opening of the request, nil when it opened by itself.
    let openingId: PaymentRequestsModel.Opening.ID?
    /// Set for the first payment of a subscription, approved by the swipe that subscribed.
    let firstPayment: SubscriptionFirstPayment?
    var paymentContext: ContactPaymentContext?
    var isSuspendedForAppLock = false

    init(
        request: PaykitIncomingRequest,
        session: PubkyProfileManager.SignedInSession?,
        openingId: PaymentRequestsModel.Opening.ID? = nil,
        firstPayment: SubscriptionFirstPayment? = nil
    ) {
        self.request = request
        self.session = session
        self.openingId = openingId
        self.firstPayment = firstPayment
    }

    func visibleRequest(
        session: PubkyProfileManager.SignedInSession?,
        paymentContext: ContactPaymentContext?,
        now: Date = Date()
    ) -> PaykitIncomingRequest? {
        guard let request, matchesSession(session), paymentContext == self.paymentContext, !request.isExpired(at: now) else { return nil }
        return request
    }

    func matchesSession(_ session: PubkyProfileManager.SignedInSession?) -> Bool {
        session != nil && session == self.session
    }

    func clear() {
        request = nil
        resolvedRoute = nil
        isSuspendedForAppLock = false
    }

    func dismiss(app: AppViewModel, wallet: WalletViewModel, speed: TransactionSpeed) {
        if isSuspendedForAppLock, let paymentContext, app.ownsContactPaymentContext(paymentContext) {
            app.resetSendState()
            wallet.resetSendState(speed: speed)
        }
        clear()
    }

    func ownsSheet(_ sheets: SheetViewModel) -> Bool {
        sheets.activeSheetConfiguration?.id == .send &&
            (sheets.activeSheetConfiguration?.data as? SendConfig)?.preparation === self && !sheets.isReplacingSheet
    }

    func ownsResolvedContext(session: PubkyProfileManager.SignedInSession?, app: AppViewModel, sheets: SheetViewModel) -> Bool {
        guard resolvedRoute != nil, let request, let paymentContext else { return false }
        return matchesSession(session) && ownsSheet(sheets) &&
            app.contactPaymentContext == paymentContext &&
            paymentContext.incomingPaymentRequest?.id == request.id
    }

    func suspendForAppLock(sheets: SheetViewModel) {
        guard resolvedRoute != nil, ownsSheet(sheets) else { return }
        isSuspendedForAppLock = true
    }

    func retainReviewOnAppLock(
        root: SendRoute,
        path: [SendRoute],
        isSubmittingPayment: Bool,
        isHardwarePayment: Bool,
        session: PubkyProfileManager.SignedInSession?,
        app: AppViewModel,
        sheets: SheetViewModel
    ) -> Bool {
        let route = path.last ?? root
        let reviewRoute = route == .pin ? path.dropLast().last ?? root : route
        guard isSuspendedForAppLock, reviewRoute == .confirm,
              !isSubmittingPayment, !isHardwarePayment, !app.paykitUsesUsdt,
              ownsResolvedContext(session: session, app: app, sheets: sheets)
        else { return false }
        // The lock can have closed a warning or the PIN of this payment.
        firstPayment?.leaveToUser()
        resolvedRoute = .confirm
        return true
    }

    func complete(
        route: SendRoute,
        session: PubkyProfileManager.SignedInSession?,
        app: AppViewModel,
        sheets: SheetViewModel
    ) -> Bool {
        guard !Task.isCancelled, ownsSheet(sheets), paymentContext != nil,
              visibleRequest(session: session, paymentContext: app.contactPaymentContext) != nil
        else { return false }
        firstPayment?.opened(route)
        resolvedRoute = route
        return true
    }
}
