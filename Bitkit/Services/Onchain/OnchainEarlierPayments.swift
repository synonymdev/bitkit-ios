import BitkitCore
import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// What the user is asked before a payment to a person whom an earlier payment from Savings may still reach.
struct EarlierPaymentQuestion: Equatable {
    /// What the user can do about the earlier payment itself.
    enum WayOut: Equatable {
        /// It closed and the network lost it.
        case sendAgain
        /// Its send is still open, so it is retried on Payment Pending and nowhere else.
        case viewPending(txid: String, requestId: PaykitPaymentRequest.ID?)
        case viewActivity(OnchainActivity)
        case none
    }

    /// The newest transaction of the earlier payment, one of `txids`.
    var txid: String
    var txids: [String]
    var isDropped: Bool
    var amountSats: UInt64?
    /// A name, or a shortened address or key.
    var recipient: String
    var wayOut: WayOut
    /// False where bitkit-core refuses the new payment.
    var canPayAnyway: Bool
    var activity: OnchainActivity?
}

/// An earlier transfer to Spending that can still go through. It can only wait: Bitkit does not send it again.
struct EarlierTransfer: Equatable {
    var txid: String
    var amountSats: UInt64
    /// Its send is still open, and shows on Payment Pending.
    var isPending: Bool
    var activity: OnchainActivity?
}

/// The question before a payment to a person whom an earlier payment from Savings may still reach, and its answers.
struct OnchainEarlierPayments {
    /// The records of the earlier payment do not tell enough to send it again.
    struct Unreadable: Error {}

    private static let context = "OnchainEarlierPayments"
    private static let shortLength = 17

    var openPayments = OnchainOpenPayments.shared
    var wallet: any OnchainBackend = OnchainWallets.sending
    var attempts = OnchainSendAttemptService.shared
    var requestOfPayment: ([String]) async throws -> (id: PaykitPaymentRequest.ID, payer: String)? = {
        try await PaykitPaymentProofService.shared.requestOfOnchainPayment($0)
    }

    /// Leaves a request to the user for good. Throws when a payment of it runs or is done.
    var markManualOnly: (PaykitPaymentRequest) async throws -> Void = {
        try await PaykitAllowanceExecutor.shared.markManualOnly($0)
    }

    /// What to ask before `payment`, nil for nothing: only a payment to the same person is asked about. It asks no server
    /// and waits for no wallet.
    ///
    /// - Parameter contactName: The name of the saved contact with one of these public keys.
    func question(before payment: OnchainNewPayment, contactName: ([String]) -> String?) async -> EarlierPaymentQuestion? {
        guard case let .same(earlier) = await openPayments.conflict(with: payment) else { return nil }
        // The open send stops this one and leads to Payment Pending
        guard !(earlier.source == .attempt && payment.isFromSavings) else { return nil }
        let isSameAddress = await openPayments.recipient(of: earlier).isAt(payment.address)
        return await question(earlier, payment, canPayAnyway: !(payment.isFromSavings && isSameAddress), contactName: contactName)
    }

    /// What to ask after bitkit-core refused `payment` because of the payment `txid`. Nil when that is not open any more,
    /// or when a coin of it is gone and it cannot be sent again before the payment that took the coin is settled.
    func question(afterRefusalFor txid: String, of payment: OnchainNewPayment, contactName: ([String]) -> String?) async -> EarlierPaymentQuestion? {
        await openPayments.refresh()
        guard let earlier = openPayments.list.first(where: { $0.txids.contains(txid.lowercased()) }) else { return nil }
        if earlier.state == .dropped, earlier.source == .entry, await hasLostCoin(earlier.txid) {
            return nil
        }
        return await question(earlier, payment, canPayAnyway: false, contactName: contactName)
    }

    /// Whether a coin of the dropped payment `txid` was spent or is held by another one. False when that cannot be told:
    /// a coin of an address type that is off is missing in the list too.
    private func hasLostCoin(_ txid: String) async -> Bool {
        // A payment kept for its new fee can hold the coins of this one
        await attempts.discardHeldCandidate()
        do {
            let spendable = try await Set(wallet.spendableOutputs()
                .map { OnchainOutpoint(txid: $0.outpoint.txid.lowercased(), vout: $0.outpoint.vout) })
            let typesOn = try await wallet.monitoredAddressTypes()
            for coin in await openPayments.coins(of: txid) ?? [] where !spendable.contains(coin) {
                if let type = await openPayments.type(of: coin), typesOn.contains(type) {
                    return true
                }
            }
        } catch {
            Logger.warn("Failed to read the coins of an earlier payment: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
        return false
    }

    private func question(
        _ earlier: OnchainOpenPayment, _ payment: OnchainNewPayment, canPayAnyway: Bool, contactName: ([String]) -> String?
    ) async -> EarlierPaymentQuestion {
        let recipient = await openPayments.recipient(of: earlier)
        let activity = await openPayments.activity(ofAny: earlier.txids)
        let attempt = await openPayments.attempt(of: earlier)
        let isDropped = earlier.state == .dropped
        let name = [contactName(recipient.contacts), payment.recipientName].compactMap { $0 }.first { !$0.isEmpty }
        let key = [recipient.addresses.last, recipient.contacts.last, payment.address].compactMap { $0 }.first { !$0.isEmpty }
        let wayOut: EarlierPaymentQuestion.WayOut = if earlier.source == .attempt {
            .viewPending(txid: earlier.txid, requestId: attempt?.requestId)
        } else if let activity {
            isDropped && !earlier.isTransfer && !activity.isTransfer ? .sendAgain : .viewActivity(activity)
        } else {
            .none
        }
        return EarlierPaymentQuestion(
            txid: earlier.txid, txids: earlier.txids, isDropped: isDropped, amountSats: activity?.value ?? attempt?.amountSats,
            recipient: name ?? key?.ellipsis(maxLength: Self.shortLength) ?? "", wayOut: wayOut, canPayAnyway: canPayAnyway, activity: activity
        )
    }

    /// The earlier transfer to ask about before another one. An open send stops one from Savings by itself.
    func transfer(isFromSavings: Bool) async -> EarlierTransfer? {
        guard let earlier = await openPayments.openTransfer() else { return nil }
        let isPending = earlier.source == .attempt
        guard !(isPending && isFromSavings) else { return nil }
        let activity = await openPayments.activity(ofAny: earlier.txids)
        let attempt = await openPayments.attempt(of: earlier)
        guard let amountSats = activity?.value ?? attempt?.amountSats else { return nil }
        return EarlierTransfer(txid: earlier.txid, amountSats: amountSats, isPending: isPending, activity: activity)
    }

    /// The payment that was open when an allowance left the request to the user. Nil when none was.
    func paymentHolding(_ requestId: PaykitPaymentRequest.ID) async -> OnchainActivity? {
        guard let txid = openPayments.heldRequestTxid(requestId) else { return nil }
        return await activity(of: txid)
    }

    /// The activity of the payment `txid`, nil when there is none.
    func activity(of txid: String) async -> OnchainActivity? {
        await openPayments.activity(ofAny: [txid])
    }

    // MARK: - Answers

    /// Whether the earlier payment may be sent again, asked before the user approves it. What cannot be read refuses.
    func checkSendAgain(
        _ question: EarlierPaymentQuestion, authorize: (_ payment: OnchainSendAgain, _ isApproved: Bool) async throws -> PaykitPreciseInstant?
    ) async throws {
        _ = try await authorize(closedPayment(question), false)
    }

    /// Sends the earlier payment again, unchanged, in the place of the payment under review, after the user approved it.
    ///
    /// - Parameter request: The request under review. It is left to the user for good first: when that fails, or a payment
    ///   of it runs or is done, nothing is sent.
    func sendAgain(
        _ question: EarlierPaymentQuestion, insteadOf request: PaykitPaymentRequest?,
        authorize: (_ payment: OnchainSendAgain, _ isApproved: Bool) async throws -> PaykitPreciseInstant?
    ) async throws -> OnchainSendOutcome {
        if let request {
            try await markManualOnly(request)
        }
        // A payment kept for its new fee can hold the coins of this one
        await attempts.discardHeldCandidate()
        let deadline = try await authorize(closedPayment(question), true)
        return try await wallet.sendAgain(txid: question.txid, deadline: deadline)
    }

    /// To be called once the user approved the payment under review instead, right before it is handed over: an app that
    /// ends in between keeps a note too many and never a payment without its note. Nothing here stops the payment.
    func payAnyway(_ question: EarlierPaymentQuestion, request: PaykitPaymentRequest?) async {
        Logger.info("Paying although an earlier payment can still go through", context: Self.context)
        openPayments.markAnotherMade(txids: question.txids)
        guard let request else { return }
        do {
            try await markManualOnly(request)
        } catch {
            Logger.warn("Failed to leave a request to the user: \(OnchainWalletService.redacted(error))", context: Self.context)
        }
    }

    private func closedPayment(_ question: EarlierPaymentQuestion) async throws -> OnchainSendAgain {
        guard let activity = question.activity else { throw Unreadable() }
        // The order behind a transfer is not known any more, and Blocktank no longer sells channels
        guard question.wayOut == .sendAgain else { throw OnchainSendAgain.TransferUnavailable() }
        let paidBy = try await requestOfPayment(question.txids)
        return OnchainSendAgain(
            closedTo: activity.address, amountSats: activity.value, txids: question.txids, orderId: nil, requestId: paidBy?.id,
            payer: paidBy?.payer, walletIndex: wallet.currentWalletIndex
        )
    }

    /// Why a payment was not sent again, nil without a reason that has a text of its own.
    static func refusal(of error: Error) -> OnchainRefusal? {
        if let refusal = OnchainError.of(error)?.refusalOnSendAgain {
            return refusal
        }
        switch error {
        case let notSent as PreparedOnchainSendNotSubmitted: return refusal(of: notSent.underlying)
        case OnchainSendAttemptError.retryUnavailable: return OnchainRefusal(key: "wallet__send_again_not_dropped")
        case OnchainSendAttemptError.retryRefused: return OnchainRefusal(key: "wallet__send_again_refused")
        default: return nil
        }
    }
}
