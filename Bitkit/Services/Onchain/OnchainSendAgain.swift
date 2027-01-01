import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// A payment to be sent once more, with what its checks read.
struct OnchainSendAgain {
    /// A transfer to Spending that pays a Blocktank order, which Bitkit no longer buys.
    struct TransferUnavailable: Error {}

    /// The attempt itself for an open payment. A closed one has none left, so it holds what is known of the payment.
    let attempt: OnchainSendAttempt
    /// Its attempt ended as accepted, and its request may have its proof already.
    let isClosed: Bool

    init(open attempt: OnchainSendAttempt) {
        self.attempt = attempt
        isClosed = false
    }

    /// - Parameters:
    ///   - txids: Every transaction of the payment. A proof may name any of them.
    ///   - payer: The profile that paid the request.
    init(
        closedTo address: String, amountSats: UInt64, txids: [String], orderId: String?, requestId: PaykitPaymentRequest.ID?, payer: String?,
        walletIndex: Int
    ) {
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: walletIndex), requestId: requestId, orderId: orderId,
            address: address, amountSats: amountSats, isMaxAmount: false, status: .accepted, txid: txids.last
        )
        attempt.recoveryContext = OnchainSendRecoveryContext(inputs: [], satsPerVbyte: 0, paymentIdentity: payer, candidateTxids: txids)
        self.attempt = attempt
        isClosed = true
    }

    /// Asked at the tap, so that the user is told before anything else.
    func checkOrder() throws {
        guard attempt.orderId == nil else { throw TransferUnavailable() }
    }

    /// Whether the payment may be sent again now, asked right before the broadcast and after the approval and the PIN,
    /// which are the screen's. What cannot be read refuses.
    ///
    /// Returns the time the request has to be paid by. The caller hands it to the wallet, which looks at it once more
    /// when it broadcasts.
    ///
    /// - Parameter isApproved: False before the user approved it: then no proof is changed.
    @MainActor
    func authorize(
        isApproved: Bool = true, requests: PaykitPaymentRequestManager, proofs: PaykitPaymentProofService,
        exit: (OnchainSendAttempt) async throws -> Void = { try await SparkExitFundingRelease.authorizePayAgain($0) }
    ) async throws -> PaykitPreciseInstant? {
        try checkOrder()
        try await exit(attempt)
        guard attempt.requestId != nil else { return nil }
        let deadline = try await requests.ensureOnchainRecoveryAllowed(
            attempt, isClosed: isClosed, restoreStartedProof: isApproved, proofService: proofs
        ).paymentDeadline
        guard let payer = attempt.recoveryContext?.paymentIdentity else { throw PaykitPaymentRequestError.requestUnavailable }
        try await proofs.requireRecoveryPayer(payer)
        try PaykitPaymentRequest.checkPaymentDeadline(deadline)
        return deadline
    }

    /// Sends the payment of an open attempt again. It is checked before the user approves anything, so that nobody enters
    /// a PIN for a retry that is refused, and once more right before the broadcast.
    ///
    /// - Parameters:
    ///   - check: `authorize`, told whether the user approved.
    ///   - authenticate: The PIN or biometrics.
    ///   - send: Asks for the approval of the amount and the fee, and calls `authorize` right before the broadcast.
    @MainActor
    static func retry<Outcome>(
        _ attempt: OnchainSendAttempt, check: @escaping (OnchainSendAgain, _ isApproved: Bool) async throws -> PaykitPreciseInstant?,
        authenticate: @escaping () async throws -> Void,
        send: (_ deadline: PaykitPreciseInstant?, _ authorize: @escaping (OnchainSendAttempt) async throws -> Void) async throws -> Outcome
    ) async throws -> Outcome {
        let deadline = try await check(OnchainSendAgain(open: attempt), false)
        return try await send(deadline) { attempt in
            try await authenticate()
            guard try await check(OnchainSendAgain(open: attempt), true) == deadline else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
        }
    }
}
