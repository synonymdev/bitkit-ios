import BitkitCore
import Foundation
import Paykit

/// Why a payment Send made through Paykit sent nothing, as the user reads it.
struct PaykitSendRefused: LocalizedError, Equatable {
    /// Paykit's code or the rail's own reason, for the log and a support message.
    let reason: String
    let message: String

    var errorDescription: String? {
        message
    }
}

extension PaykitSendRefused {
    /// `minimumSats` is the least amount the endpoint takes, which only `belowMinimum` names.
    init(_ refusal: PaykitPaymentRefusal, minimumSats: UInt64 = 0) {
        self.init(
            reason: refusal.rawValue, message: t(refusal.messageKey, variables: ["amount": CurrencyFormatter.formatSats(minimumSats)])
        )
    }
}

/// Pays the request or the contact Send shows through Paykit, once per approval, and finds the screen that follows.
@MainActor
struct PaykitSend {
    let context: ContactPaymentContext
    var host: PaykitRequestsHost = PaykitWalletRequests.shared
    var sends: PaykitRailOnchainSends = .shared
    var attempts: OnchainSendAttemptService = .shared
    var effects = PaykitAppOutcomeEffects.live
    var rails: PaykitPaymentRails = PaykitLivePaymentRails.shared
    /// Whether the USDT wallet lists a transfer of the quote with this ID.
    var isUsdtListed: @MainActor (String) -> Bool = { id in BackupService.shared.usdtWallet?.transfers.contains { $0.id == id } == true }

    /// The reviewed `sats` at the endpoint the review showed, which was asked for exactly that amount.
    func plan(rail: PaykitMethodAttempt.Rail, sats: UInt64, destination: PaykitDestination?) throws -> PaykitPaymentPlan {
        try PaykitPaymentPlan(rail: rail, amountSats: sats, destination: reviewed(destination, units: sats))
    }

    /// Sends only the reviewed `quote`, within the most it may cost.
    func plan(usdt quote: UsdtQuote) throws -> PaykitPaymentPlan {
        var plan = PaykitPaymentPlan.usdt(units: quote.amount, feeCap: quote.maximumFee)
        plan.destination = try reviewed(context.destination(.usdt), units: quote.amount)
        plan.usdtQuoteId = quote.id
        return plan
    }

    /// Pays `sats` by the swap the review showed: only by its provider, and for at most the fee shown.
    func plan(swap: PaykitSwapRoute, sats: UInt64) throws -> PaykitPaymentPlan {
        var plan = try plan(rail: .onchain, sats: sats, destination: context.destination(.onchain, value: swap.endpoint.value))
        plan.viaSpending = true
        plan.spendingFeeCapSats = swap.reviewedFeeSats
        plan.swapProvider = swap.quote?.providerPubky
        return plan
    }

    /// Pays `sats` to the LNURL the review showed, with the comment and the tags the user gave it.
    func plan(lnurlSats sats: UInt64, comment: String, tags: [String]) throws -> PaykitPaymentPlan {
        var plan = try plan(rail: .lightning, sats: sats, destination: context.destination(.lnurl))
        plan.lnurlComment = comment.isEmpty ? nil : comment
        plan.tags = tags
        return plan
    }

    /// A request is paid at the price it named and at no other amount. A contact is asked again where another amount goes.
    private func reviewed(_ destination: PaykitDestination?, units: UInt64) throws -> PaykitDestination {
        let isRequest = context.incomingPaymentRequest != nil
        guard let destination else {
            throw PaykitSendRefused(
                reason: "no destination", message: t(isRequest ? "wallet__payment_request_refused" : "wallet__contact_pay_refused")
            )
        }
        guard destination.units == units else {
            guard isRequest else { throw PaykitDestinationChanged() }
            throw PaykitSendRefused(reason: "amount differs", message: t("wallet__payment_request_mismatch"))
        }
        return destination
    }

    /// As `result(of:isShown:)`, but nil once the screen that pays is gone, as no other one follows it then.
    func pay(_ plan: PaykitPaymentPlan, isShown: @escaping @MainActor () -> Bool) async throws -> PaykitPayment? {
        let payment = try await result(of: plan, isShown: isShown)
        return isShown() ? payment : nil
    }

    /// Pays `plan`. `isShown` tells whether the screen that pays is still there to show the end; without it the app says it
    /// instead. Throws only when nothing was sent, and `PaykitDestinationChanged` when that is because the payee's details are
    /// others than those reviewed, or the request ended.
    func result(of plan: PaykitPaymentPlan, isShown: @escaping @MainActor () -> Bool) async throws -> PaykitPayment {
        let payment: PaykitPayment
        do {
            payment = try await PaykitDispatchWait.$isShown.withValue({ isShown() }) {
                if let request = context.incomingPaymentRequest {
                    try await host.pay(request, plan: plan)
                } else {
                    try await host.payContact(context.publicKey, plan: plan)
                }
            }
        } catch {
            if let refused = usdtRefusal(error, of: plan) {
                payment = refused
            } else if PaykitRequestsError.isQuietEnd(error, isShown: true) {
                throw CancellationError()
            } else if isShown() {
                throw error
            } else {
                await tellUnsent()
                throw CancellationError()
            }
        }
        if case let .refused(code) = payment.result {
            if !isShown() {
                await tellUnsent()
            }
            if isDestinationChanged(code) {
                guard isShown() else { throw CancellationError() }
                throw PaykitDestinationChanged()
            }
        }
        if case let .outcome(outcome) = payment.result, case .paid = PaykitOutcomeRank(outcome) {
            // Before Sent opens, whose details show it. The outcome's own handling, which does the same, can still be waiting.
            await effects.link(payment.attempt, to: context.publicKey)
        }
        // Send shows how a payment ended, but not that it may have been paid already.
        if case let .outcome(outcome) = payment.result, let notice = PaykitAppOutcomeEffects.notice(for: outcome, attempt: payment.attempt),
           !isShown() || notice == .needsCheck, await !isOnlyUnwritten(outcome, isShown: isShown())
        {
            await tell(notice)
        }
        return payment
    }

    /// Says that a contact's payment, whose screen is gone, sent nothing. A request shows in its list that it is still open.
    func tellUnsent() async {
        guard context.incomingPaymentRequest == nil else { return }
        await tell(.contactPaymentFailed)
    }

    private func tell(_ notice: PaykitAppOutcomeEffects.Notice) async {
        guard context.isPayerSignedIn else { return }
        effects.notify(notice)
    }

    /// Whether Paykit only doubts a payment that the app saw settle, as while its service is away. Send follows an attempt from its next
    /// screen on, so before that its method's word counts. That screen goes on to show it as sent.
    private func isOnlyUnwritten(_ outcome: PaymentOutcome, isShown: Bool) async -> Bool {
        guard PaykitOutcomeRank(outcome) == .needsCheck else { return false }
        if isShown, case .paidOutcomeUnwritten = outcome {
            return true
        }
        return await effects.isPaidInApp(PaykitOutcomeRank.attemptId(outcome))
    }

    /// Paykit can throw why it refused a payment instead of returning it. For USDT, whose review stays open on any error, both end
    /// the same when Bitkit has words for the reason. Nil for every other error, and once the wallet lists the transfer.
    private func usdtRefusal(_ error: Error, of plan: PaykitPaymentPlan) -> PaykitPayment? {
        guard let quoteId = plan.usdtQuoteId, !isUsdtListed(quoteId),
              let result = (error as? WalletError).flatMap(PaykitWalletRequests.refusal)
        else { return nil }
        if case let .refused(code) = result, PaymentRequestObstacle(refusal: code) == .refused, !isDestinationChanged(code) {
            return nil
        }
        return PaykitPayment(result: result, attempt: nil)
    }

    /// Pays the reviewed USDT `quote`. Throws only when nothing was sent: why, or `CancellationError` once `isShown` says that
    /// Send doesn't have the payment any more. The review can still be there then, and shows any other payment as submitted.
    /// One refused as its request expired or was paid ends in `CancellationError` too, after `onOpen` got the screen that says why.
    ///
    /// The sheet opening `session` pays once (see `UsdtSendAttempts`): another payment for it is refused as pending, unless the
    /// first one surely sent nothing.
    func pay(
        usdt quote: UsdtQuote, for session: UsdtSendSession, isShown: @escaping @MainActor () -> Bool, onOpen: (SendRoute) -> Void
    ) async throws -> PaykitPayment {
        guard UsdtSendAttempts.shared.start(session.id) else { throw UsdtError.PendingTransfer }
        let payment: PaykitPayment
        do {
            payment = try await result(of: plan(usdt: quote), isShown: isShown)
        } catch {
            UsdtSendAttempts.shared.release(session.id)
            if error is PaykitDestinationChanged {
                // The review of the new details makes its own payment instead of going on with this one.
                session.payment = nil
            }
            throw error
        }
        if isRequestOver(payment) {
            if !isPaidBefore(payment) {
                UsdtSendAttempts.shared.release(session.id)
            }
            if isShown() {
                await onOpen(route(after: payment))
            }
            throw CancellationError()
        }
        if let error = failure(payment) {
            UsdtSendAttempts.shared.release(session.id)
            throw isShown() ? error : CancellationError()
        }
        return payment
    }

    /// Whether Paykit refused `payment` because the request expired, or was paid before or may have been. Nothing was sent, and the
    /// review doesn't offer it for another try.
    func isRequestOver(_ payment: PaykitPayment) -> Bool {
        guard !isPaidBefore(payment) else { return true }
        guard context.incomingPaymentRequest != nil, case let .refused(code) = payment.result else { return false }
        return PaymentRequestObstacle(refusal: code) == .expired
    }

    /// As by another wallet of this identity.
    private func isPaidBefore(_ payment: PaykitPayment) -> Bool {
        switch payment.result {
        case .mayBePaid: true
        case let .refused(code):
            context.incomingPaymentRequest != nil && [.alreadyPaid, .mayBePaid].contains(PaymentRequestObstacle(refusal: code))
        case .outcome, .unknown: false
        }
    }

    /// Whether the user reviews the payment again, also after its record kept changing until Paykit gave up. A contact that lists
    /// no destination any more, or whose apps send no private lists any more, is asked again too. That finds its public details,
    /// or says why it can't be paid. So is a request that ended, whose review then closes and says so.
    private func isDestinationChanged(_ code: String) -> Bool {
        let isRequest = context.incomingPaymentRequest != nil
        return ["destination_changed", "public_endpoint_changed", "conflict"].contains(code)
            || (isRequest ? PaykitWalletRequests.unavailableCodes : ["no_destination", "no_private_lists"]).contains(code)
    }

    /// The mining fee the payment takes, when it sent nothing because that is more than the user reviewed.
    func feeAboveReviewed(_ payment: PaykitPayment) -> UInt64? {
        guard let attempt = payment.attempt, attempt.state == .failed, attempt.failureReason == PaykitLivePaymentRails.feeAboveReviewed else {
            return nil
        }
        return sends.send(attempt.attemptId)?.refusedFeeSats
    }

    /// Whether a payment from Spending sent nothing because the way the user reviewed is gone or costs more now.
    func isSpendingOutdated(_ payment: PaykitPayment) -> Bool {
        guard let attempt = payment.attempt, attempt.state == .failed, attempt.viaSpending else { return false }
        return attempt.failureReason == PaykitLivePaymentRails.feeAboveReviewed || attempt.refusal == .routeChanged
    }

    /// The screen Send opens after `payment`, whose end `app` then tells. Nil when Send left the payment while that was found out: the
    /// screen would open on what Send shows by now.
    func nextScreen(
        after payment: PaykitPayment, retryRoute: SendRetryRoute, routingCacheResetAttempted: Bool, in app: AppViewModel
    ) async -> SendRoute? {
        let route = await route(after: payment, retryRoute: retryRoute, routingCacheResetAttempted: routingCacheResetAttempted)
        await follow(payment, to: route, in: app)
        guard app.ownsContactPaymentContext(context) else {
            if failure(payment) != nil {
                await tellUnsent()
            }
            return nil
        }
        return route
    }

    /// Where Send goes after `payment`. Only a payment that sent nothing leads to a screen that offers to pay again.
    func route(
        after payment: PaykitPayment, retryRoute: SendRetryRoute = .confirm, routingCacheResetAttempted: Bool = false
    ) async -> SendRoute {
        if let error = failure(payment) {
            if payment.attempt?.refusal == .earlierSendOpen {
                return await SendConfirmationView.onchainPendingRoute(using: attempts)
            }
            return .failure(SendFailureContext(
                error: error,
                retryRoute: retryRoute,
                routingCacheResetAttempted: routingCacheResetAttempted,
                paymentRequest: payment.attempt?.bolt11,
                contactPaymentContext: context
            ))
        }
        guard case let .outcome(outcome) = payment.result else { return .unclearPending }
        if case .paid = PaykitOutcomeRank(outcome) {
            return successRoute(payment.attempt, attemptId: PaykitOutcomeRank.attemptId(outcome))
        }
        return await pendingRoute(payment.attempt, retryRoute: retryRoute)
    }

    /// Has `app` tell the pending screen of `route` how a Lightning payment ends, a swap's hold payment included. Called
    /// before the screen opens, it also reads an end that came in before: no later event reports that one. The pending
    /// screen of an on-chain payment finds out by itself.
    func follow(_ payment: PaykitPayment, to route: SendRoute, in app: AppViewModel) async {
        guard let attemptId = payment.result.attemptId else { return }
        switch route {
        case let .pending(paymentHash?, _, _):
            await app.followPendingPayment(paymentHash, attemptId: attemptId, context: context) {
                await end(of: payment, paymentHash: paymentHash)
            }
        case .onchainOperationPending, .sparkWithdrawalPending:
            app.followPayment(attemptId: attemptId, context: context)
        default:
            break
        }
    }

    /// How the Lightning payment ended, nil while it is open or can't be read.
    private func end(of payment: PaykitPayment, paymentHash: String) async -> SendSheetPendingResolution? {
        let status = try? await rails.lightningPayment(paymentHash: paymentHash)?.status
        switch status {
        case .succeeded:
            return SendSheetPendingResolution(paymentHash: paymentHash, success: true)
        case .failed, nil:
            // An invoice may be tried twice, so only this attempt's own failure ends it, or its expiry when Spark never lists
            // it. A swap's hold invoice is paid once.
            if let attempt = payment.attempt, attempt.rail == .lightning {
                guard await rails.isLightningSendOver(attempt) else { return nil }
            } else if status == nil {
                return nil
            }
            let reason = await rails.lightningFailureReason(paymentHash: paymentHash)
            return SendSheetPendingResolution(paymentHash: paymentHash, success: false, failureReason: reason)
        case .pending:
            return nil
        }
    }

    /// Why `payment` sent nothing; nil once it paid, is on its way, or may have gone out.
    func failure(_ payment: PaykitPayment) -> Error? {
        switch payment.result {
        case .unknown, .mayBePaid:
            return nil
        case let .refused(code):
            let isRequest = context.incomingPaymentRequest != nil
            let otherwise = isRequest ? "wallet__payment_request_refused" : "wallet__contact_pay_refused"
            let messageKey = PaymentRequestDisplay.refusalKey(code, isRequest: isRequest, otherwise: otherwise)
            return PaykitSendRefused(reason: code, message: t(messageKey))
        case let .outcome(outcome):
            guard case .failed = PaykitOutcomeRank(outcome) else { return nil }
            guard let refusal = payment.attempt?.refusal, refusal.nodeReason == nil else {
                return AppError(paymentFailureReason: payment.attempt?.refusal?.nodeReason)
            }
            return PaykitSendRefused(refusal)
        }
    }

    private func successRoute(_ attempt: PaykitMethodAttempt?, attemptId: String) -> SendRoute {
        guard let attempt, case let .wallet(id) = effects.activity(of: attempt) else { return .success(paymentId: attemptId) }
        return .success(paymentId: id, walletId: attempt.signedTransaction?.walletId ?? WalletScope.default)
    }

    /// The pending screen that follows the payment on the rail that has it.
    private func pendingRoute(_ attempt: PaykitMethodAttempt?, retryRoute: SendRetryRoute) async -> SendRoute {
        guard let attempt else { return .unclearPending }
        if attempt.rail == .lightning {
            guard let hash = attempt.paymentHash else { return .unclearPending }
            return .pending(paymentHash: hash, retryRoute: retryRoute, paymentRequest: attempt.bolt11)
        }
        guard let send = sends.send(attempt.attemptId) else { return .unclearPending }
        switch send.route {
        case .savings:
            let requestId = PaykitLivePaymentRails.requestId(attempt.attemptId)
            guard let context = try? await attempts.pendingContext(requestId: requestId, txid: send.txid ?? send.candidateTxid) else {
                return .unclearPending
            }
            return .onchainOperationPending(context)
        case .spark:
            return .sparkWithdrawalPending(SparkWithdrawalAttempt(address: send.address, amountSats: send.sats))
        case .swap:
            guard let hash = send.holdHash else { return .unclearPending }
            return .pending(paymentHash: hash, retryRoute: .amount, paymentRequest: nil)
        case .signed:
            guard let signed = attempt.signedTransaction else { return .unclearPending }
            return .hardwarePending(attemptId: attempt.attemptId, walletId: signed.walletId, transactionId: signed.txid)
        }
    }
}
