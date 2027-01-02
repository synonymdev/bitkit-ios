import BitkitCore
import Combine
import Foundation
import LDKNode
import os
import struct Paykit.Amount
import struct Paykit.MethodPayment

/// The wallet's real rails under the Paykit payment method: Lightning through `LightningService` (channels, else Spark),
/// LNURL-pay through bitkit-core, on-chain through `OnchainSendAttemptService` from savings, or from spending as a Spark
/// withdrawal, else a Pubky Swaps route.
final class PaykitLivePaymentRails: PaykitPaymentRails, @unchecked Sendable {
    static let shared = PaykitLivePaymentRails()

    /// The `@AppStorage` keys `WalletViewModel` keeps the sendable balances under, updated on every balance change.
    static let lightningSendableKey = "maxSendLightningSats"
    static let onchainSendableKey = "spendableOnchainBalanceSats"
    /// Marks the `OnchainSendRequestID` of a v0.2 attempt, which has no v0.1 counterparty.
    static let requestCounterparty = "paykit-v0.2"
    /// Why a savings payment sent nothing: its transaction would pay more than the fee the user reviewed.
    static let feeAboveReviewed = "fee above the reviewed fee"

    private let lightning: LightningService
    private let balances: UserDefaults
    private let plans: PaykitPaymentPlans
    private let sends: PaykitRailOnchainSends
    private let onchainReads: PaykitOnchainReads
    private let signedSends: PaykitSignedSends
    private let swaps: PaykitSwaps
    private let paymentTags: PaykitPaymentTags
    /// Whether the activity has the send with this payment hash as paid.
    private let hasPaidActivity: @Sendable (String) async throws -> Bool
    /// The savings wallet's journal of sends, and the node that makes them.
    private let savingsSends: OnchainSendAttemptService
    private let savingsNode: any OnchainSending
    private let isNodeOn: @Sendable () -> Bool
    /// The app's look at the chain after an accepted send from savings, as after one typed by hand, and for a payment whose
    /// proof is here before it is, which the app sets once it runs. Without it the Savings balance follows at the next
    /// regular look.
    var lookAtSavings: (@Sendable () async -> Void)?
    /// The payers' attempts it was asked to look for, as Paykit asks about a payment until it has arrived.
    private let lookedFor = OSAllocatedUnfairLock(initialState: Set<String>())

    init(
        lightning: LightningService = .shared,
        balances: UserDefaults = .standard,
        plans: PaykitPaymentPlans = .shared,
        sends: PaykitRailOnchainSends = .shared,
        onchainReads: PaykitOnchainReads? = nil,
        signedSends: PaykitSignedSends = .live,
        swaps: PaykitSwaps? = nil,
        paymentTags: PaykitPaymentTags = .live,
        hasPaidActivity: @escaping @Sendable (String) async throws -> Bool = PaykitLivePaymentRails.hasPaidActivity,
        savingsSends: OnchainSendAttemptService = .shared,
        savingsNode: (any OnchainSending)? = nil,
        isNodeOn: (@Sendable () -> Bool)? = nil
    ) {
        self.lightning = lightning
        self.balances = balances
        self.plans = plans
        self.sends = sends
        self.onchainReads = onchainReads ?? .live(lightning)
        self.signedSends = signedSends
        self.swaps = swaps ?? .live(lightning)
        self.paymentTags = paymentTags
        self.hasPaidActivity = hasPaidActivity
        self.savingsSends = savingsSends
        self.savingsNode = savingsNode ?? lightning
        self.isNodeOn = isNodeOn ?? { lightning.isRunning }
    }

    // MARK: Local reads

    func isNodeRunning() -> Bool {
        isNodeOn()
    }

    func spendableSats() -> (lightning: UInt64, onchain: UInt64) {
        (
            // A balance update stores the limit: a channel or Spark that can send since counts before that ends.
            max(
                UInt64(max(0, balances.integer(forKey: Self.lightningSendableKey))),
                isNodeOn() ? lightning.usableChannelsSendableSats : 0,
                lightning.channelFreeRail?.readySendableSats ?? 0
            ),
            UInt64(max(0, balances.integer(forKey: Self.onchainSendableKey)))
        )
    }

    func stagedPlan() -> PaykitPaymentPlan? {
        plans.current
    }

    func stagedPlan(for payment: MethodPayment) -> PaykitPaymentPlan? {
        plans.plan(for: payment)
    }

    func began(_ plan: PaykitPaymentPlan, attemptId: String) -> Bool {
        plans.began(plan, attemptId: attemptId)
    }

    func preview() -> PaykitPreview? {
        plans.preview
    }

    func estimatedSats(_ amount: Amount) -> UInt64? {
        let currency = CurrencyService.shared
        guard let rate = currency.loadCachedRates().flatMap({ currency.getCurrentRate(for: amount.asset.uppercased(), from: $0) }),
              let value = Double(amount.value)
        else { return nil }
        return CurrencyViewModel.sats(fiatAmount: value, rate: rate.rate)
    }

    func paymentHash(bolt11: String) -> String? {
        guard let invoice = try? LDKNode.Bolt11Invoice.fromStr(invoiceStr: bolt11) else { return nil }
        return String(invoice.paymentHash()).lowercased()
    }

    // MARK: Lightning

    func sparkAlonePays(bolt11: String, amountSats: UInt64) -> Bool {
        lightning.sparkAlonePays(bolt11: bolt11, amountSats: amountSats)
    }

    func invoiceRefusal(bolt11: String, amountMsats: UInt64?) -> PaykitPaymentRefusal? {
        Self.invoiceRefusal(bolt11: bolt11, amountMsats: amountMsats, now: lightning.now())
    }

    static func invoiceRefusal(
        bolt11: String, amountMsats: UInt64?, network: LDKNode.Network = Env.network, now: Date = Date()
    ) -> PaykitPaymentRefusal? {
        guard let invoice = try? LDKNode.Bolt11Invoice.fromStr(invoiceStr: bolt11), invoice.network() == network else { return .invoiceInvalid }
        if let amountMsats, let asked = invoice.amountMilliSatoshis(), asked != amountMsats {
            return .invoiceAmountDiffers
        }
        return Double(expiresAt(invoice)) <= now.timeIntervalSince1970 ? .invoiceExpired : nil
    }

    private static func expiresAt(_ invoice: LDKNode.Bolt11Invoice) -> UInt64 {
        invoice.secondsSinceEpoch().saturatingAdd(invoice.expiryTimeSeconds())
    }

    /// `LightningService` keys a send by its payment hash on both rails, so the journal's hash is the attempt's key.
    func payLightning(
        bolt11: String,
        amountMsats: UInt64,
        maxFeeMsats: UInt64?,
        attemptId _: String,
        tags: [String],
        sparkOnly: Bool,
        onAdmitted: @escaping @Sendable (PaykitLightningRail) throws -> Void
    ) async throws {
        guard let invoice = try? LDKNode.Bolt11Invoice.fromStr(invoiceStr: bolt11) else {
            throw PaykitRailError.notSent(PaykitPaymentRefusal.invoiceInvalid.rawValue)
        }
        let sats: UInt64?
        if let invoiceMsats = invoice.amountMilliSatoshis() {
            guard invoiceMsats == amountMsats else {
                throw PaykitRailError.notSent(PaykitPaymentRefusal.invoiceAmountDiffers.rawValue)
            }
            sats = nil
        } else {
            // The rails take whole sats here, so a fraction is rounded up, as the review showed it.
            sats = PaykitBitcoin.satsRoundedUp(msats: amountMsats)
        }
        let invoiceHash = String(invoice.paymentHash())
        try await tagged(tags, invoiceHash) { keepTags in
            try await submitLightning(bolt11, sats: sats, invoiceHash: invoiceHash, maxFeeMsats: maxFeeMsats, sparkOnly: sparkOnly) { rail in
                try onAdmitted(rail)
                keepTags()
            }
        }
    }

    private func submitLightning(
        _ bolt11: String, sats: UInt64?, invoiceHash: String, maxFeeMsats: UInt64?, sparkOnly: Bool,
        onAdmitted: @escaping @Sendable (PaykitLightningRail) throws -> Void
    ) async throws {
        let admitted = SubmissionMark()
        do {
            _ = try await lightning.send(
                bolt11: bolt11,
                sats: sats,
                params: maxFeeMsats.map {
                    RouteParametersConfig(
                        maxTotalRoutingFeeMsat: $0, maxTotalCltvExpiryDelta: 1008, maxPathCount: 10, maxChannelSaturationPowerOfHalf: 2
                    )
                },
                sparkOnly: sparkOnly,
                // A send in doubt is another payment's, which keeps its own retry.
                retriesSendInDoubt: false,
                recheckBeforeSubmission: { try PaykitRailCancellation.check() },
                beforeSubmission: PaykitRailCancellation.submissionCheck(),
                onAdmitted: { rail in
                    try onAdmitted(rail == .ldk ? .ldk : .spark)
                    admitted.set()
                }
            )
        } catch {
            // The check runs only before this send submits (a Spark retry swallows its refusal), so its refusal means this
            // send sent nothing, whatever an earlier send of the invoice did: one in doubt answers pending instead.
            if PaykitRailCancellation.stoppedBeforeDispatch(error) {
                throw PaykitRailError.notSent("cancelled")
            }
            let isDuplicate = Self.isDuplicatePayment(error)
            guard !admitted.isSet || isDuplicate || Self.sentNothing(error) else { throw error }
            Logger.info("Paykit Lightning send refused before submission: \(error)", context: "PaykitRails")
            // Asking the node would wait for its start.
            if isDuplicate,
               await (try? sparkOnly && !isNodeRunning()
                   ? sparkPayment(paymentHash: invoiceHash) : lightningPayment(paymentHash: invoiceHash))?.status == .succeeded
            {
                throw PaykitRailError.notSent(PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue)
            }
            if isRestoredInvoiceRefusal(error) {
                throw PaykitRailError.notSent(PaykitPaymentRefusal.restoredInvoice.rawValue)
            }
            if Self.isInsufficientFundsRefusal(error) {
                throw PaykitRailError.notSent(PaykitWalletPaymentMethod.balanceTooLow)
            }
            throw PaykitRailError.notSent("lightning send refused")
        }
        // The hash of an earlier payment of the invoice: this send never went out.
        guard admitted.isSet else { throw PaykitRailError.notSent(PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue) }
    }

    /// Whether a pre-submission send refusal authoritatively confirmed insufficient balance on Spark.
    static func isInsufficientFundsRefusal(_ error: Error) -> Bool {
        if let refused = error as? ChannelFreeRailSendRefused {
            if refused.quotedFeeSats != nil {
                return true
            }
            if let underlying = refused.underlying {
                return isInsufficientFundsRefusal(underlying)
            }
            return false
        }
        return SparkManager.isShortBalance(error)
    }

    /// Keeps `tags` once the wallet admits `send`, right before it goes out, so a payment the app was killed during still
    /// gets them. Not earlier, as an earlier payment of the invoice that settles meanwhile would take them. A send that
    /// didn't go out after all puts back what was kept before.
    private func tagged<T>(
        _ tags: [String], _ paymentHash: String, _ send: (_ keepTags: @escaping @Sendable () -> Void) async throws -> T
    ) async throws -> T {
        let paymentTags = paymentTags
        // What was kept before, nil while the send isn't admitted.
        let replaced = OSAllocatedUnfairLock<BitkitCore.PreActivityMetadata??>(uncheckedState: nil)
        do {
            return try await send {
                guard !tags.isEmpty else { return }
                let earlier = paymentTags.save(tags, paymentHash)
                replaced.withLockUnchecked { $0 = .some(earlier) }
            }
        } catch {
            // The payment of an invoice that a duplicate was refused for is an earlier one.
            if error is PaykitRailError || Self.isDuplicatePayment(error), let earlier = replaced.withLockUnchecked({ $0 }) {
                await paymentTags.restore(earlier, paymentHash)
            }
            throw error
        }
    }

    var paymentEnds: AnyPublisher<String, Never> {
        lightning.paymentEnds.eraseToAnyPublisher()
    }

    /// The node lists a payment as failed a moment before its event with the reason is handled, so a payment made since
    /// launch waits for it.
    func lightningFailureReason(paymentHash: String) async -> PaymentFailureReason? {
        for _ in 0 ..< 10
            where lightning.nodeFailureReason(paymentHash: paymentHash) == nil && lightning.attemptRail(paymentHash: paymentHash) == .ldk
        {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return lightning.nodeFailureReason(paymentHash: paymentHash)
    }

    func sparkAttempts(paymentHash: String) async -> Int? {
        guard let payments = try? await lightning.channelFreeRailPayments() else { return nil }
        return Self.outboundAttempts(payments, paymentHash: paymentHash)
    }

    func nodeRecordMs(paymentHash: String) -> UInt64? {
        Self.nodeRecordMs(in: lightning.nodePaymentsInQueue(), paymentHash: paymentHash)
    }

    static func nodeRecordMs(in payments: [PaymentDetails]?, paymentHash: String) -> UInt64? {
        switch ldkOutbound(payments, paymentHash: paymentHash) {
        case let .found(payment): payment.timestampMs
        case .unknown: 0
        case .unavailable: nil
        }
    }

    func isLightningSendOver(_ attempt: PaykitMethodAttempt) async -> Bool {
        guard let paymentHash = attempt.paymentHash, await showsSendOver(attempt, paymentHash: paymentHash) else { return false }
        // A payment can be told as paid while the list still shows only an earlier attempt's failure. Asked after the list
        // is read, so news that came meanwhile counts.
        return !lightning.wasReportedPaid(paymentHash: paymentHash)
    }

    private func showsSendOver(_ attempt: PaykitMethodAttempt, paymentHash: String) async -> Bool {
        switch attempt.lightningSentOn {
        case .ldk:
            // The node records a payment only after it went out, and never tells the end of one it has no record of. While such a
            // one is unclear, the failure it lists can be another's.
            guard let before = attempt.nodeRecordMsBefore, !lightning.unsavedLdkSends.contains(paymentHash.lowercased()),
                  let payment = await ldkOutbound(paymentHash: paymentHash).payment
            else { return false }
            return payment.status == .failed && payment.timestampMs != before
        case .spark:
            // Asked before the list is read, so the list is no older than the sync.
            let isComplete = await hasSparkSyncedSinceExpiry(attempt)
            guard let payments = try? await lightning.channelFreeRailPayments() else { return false }
            let attempts = payments.filter {
                $0.direction == .outbound && $0.paymentHash.caseInsensitiveCompare(paymentHash) == .orderedSame
            }
            // Spark lists one entry per attempt: once it lists this send's, and none is pending or paid, this one failed.
            guard attempts.allSatisfy({ $0.status == .failed }) else { return false }
            if attempt.sparkAttemptsBefore.map({ attempts.count > $0 }) == true {
                return true
            }
            // One it doesn't list can still go out until the invoice expires, unless it came back. One that was paid can be
            // in the activity before Spark lists it.
            var isOver = isComplete
            if !isOver, let previousNumber = attempt.sparkNumberBefore {
                isOver = await lightning.hasReturnedRailSend(paymentHash: paymentHash, after: previousNumber)
            }
            guard isOver else { return false }
            return await (try? hasPaidActivity(paymentHash)) == false
        case nil:
            return false
        }
    }

    @Sendable
    static func hasPaidActivity(_ paymentHash: String) async throws -> Bool {
        guard case let .lightning(activity) = try await CoreService.shared.activity.getActivity(id: paymentHash)
        else { return false }
        return activity.txType == .sent && activity.status == .succeeded
    }

    private func hasSparkSyncedSinceExpiry(_ attempt: PaykitMethodAttempt) async -> Bool {
        guard let invoice = attempt.bolt11.flatMap({ try? LDKNode.Bolt11Invoice.fromStr(invoiceStr: $0) })
        else { return false }
        return await lightning.channelFreeRailHasSynced(after: Self.expiresAt(invoice))
    }

    static func outboundAttempts(_ payments: [ChannelFreeRailPayment], paymentHash: String) -> Int {
        payments.filter { $0.direction == .outbound && $0.paymentHash.caseInsensitiveCompare(paymentHash) == .orderedSame }.count
    }

    func lightningPayment(paymentHash: String) async throws -> PaykitRailPayment? {
        let ldk = await ldkOutbound(paymentHash: paymentHash)
        let rail = await railOutbound(paymentHash: paymentHash)
        return try Self.combined(ldk: ldk, rail: rail, latestAttempt: lightning.attemptRail(paymentHash: paymentHash)).payment
    }

    func sparkPayment(paymentHash: String) async throws -> PaykitRailPayment? {
        switch await railOutbound(paymentHash: paymentHash) {
        case let .found(payment): return payment
        case .unknown: return nil
        case .unavailable: throw ChannelFreeRailUnavailable()
        }
    }

    private func ldkOutbound(paymentHash: String) async -> LookedUp {
        await Self.ldkOutbound(lightning.nodePayments(), paymentHash: paymentHash)
    }

    private static func ldkOutbound(_ payments: [PaymentDetails]?, paymentHash: String) -> LookedUp {
        guard let payments else { return .unavailable }
        guard let payment = payments.first(where: {
            $0.direction == .outbound && hash(of: $0.kind)?.caseInsensitiveCompare(paymentHash) == .orderedSame
        }) else { return .unknown }
        return .found(PaykitRailPayment(
            status: status(payment.status),
            preimage: preimage(of: payment.kind),
            timestampMs: payment.latestUpdateTimestamp * 1000
        ))
    }

    private func railOutbound(paymentHash: String) async -> LookedUp {
        guard let payments = try? await lightning.channelFreeRailPayments() else { return .unavailable }
        guard let payment = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: paymentHash) else { return .unknown }
        return .found(PaykitRailPayment(
            status: Self.status(payment.status),
            preimage: payment.preimage,
            timestampMs: payment.timestamp > 0 ? payment.timestamp * 1000 : nil
        ))
    }

    // MARK: On-chain

    /// Savings by the node's own transactions; spending and hardware wallets by what else the wallet lists. A transaction
    /// the node no longer holds was replaced or dropped, so it paid nothing.
    func hasPaid(address: String) async throws -> Bool {
        if try await onchainReads.hasSentElsewhere(address) {
            return true
        }
        guard let payments = await onchainReads.history() else { throw PaykitRailUnavailable() }
        for payment in payments where payment.direction == .outbound && payment.status != .failed {
            guard case let .onchain(txid, _) = payment.kind, let outputs = await onchainReads.outputs(txid) else { continue }
            if Self.paidSats(outputs, to: address) > 0 {
                return true
            }
        }
        // A request's address is given out for it alone, so the chain knows of any payment these lists lack.
        guard await onchainReads.mayLackWithdrawals() else { return false }
        return try await isUsed(address)
    }

    /// A server that takes the question and never answers would outlast Paykit, which then calls a payment nobody sent
    /// pending. The lookup doesn't heed cancellation, so the wait ends without it.
    private func isUsed(_ address: String) async throws -> Bool {
        let answer = FirstResult<Result<Bool, Error>>()
        let lookup = Task {
            do {
                try await answer.resume(.success(onchainReads.isUsed(address)))
            } catch {
                answer.resume(.failure(error))
            }
        }
        let deadline = Task {
            try? await Task.sleep(for: onchainReads.lookupTimeout)
            answer.resume(.failure(PaykitRailUnavailable()))
        }
        defer {
            lookup.cancel()
            deadline.cancel()
        }
        return try await withTaskCancellationHandler {
            try await answer.value().get()
        } onCancel: {
            answer.resume(.failure(CancellationError()))
        }
    }

    func sendOnchain(
        address: String,
        sats: UInt64,
        satsPerVbyte: UInt32,
        viaSpending: Bool,
        swapProvider: String?,
        maxFeeSats: UInt64?,
        attemptId: String,
        savings: PaykitSavingsChoice,
        tags: [String]
    ) async throws -> String {
        guard viaSpending else {
            return try await sendFromSavings(
                address: address, sats: sats, satsPerVbyte: satsPerVbyte, maxFeeSats: maxFeeSats, attemptId: attemptId, choice: savings,
                tags: tags
            )
        }
        let spark = await PaykitSpendingQuote.Spark.live
        // It may be this very payment, tried earlier, so a swap doesn't pay it either.
        guard !spark.isWithdrawalSettling else { throw PaykitRailError.notSent(PaykitPaymentRefusal.withdrawalSettling.rawValue) }
        guard !Task.isCancelled else { throw PaykitRailError.notSent("cancelled") }
        // Only the reviewed way pays: neither stands in for the other, so the user reviews another one first.
        guard let swapProvider else {
            guard spark.balanceSats >= sats else { throw PaykitRailError.notSent(PaykitPaymentRefusal.routeChanged.rawValue) }
            return try await sendThroughSpark(address: address, sats: sats, maxFeeSats: maxFeeSats, attemptId: attemptId, tags: tags)
        }
        return try await sendThroughSwap(
            address: address, sats: sats, provider: swapProvider, maxFeeSats: maxFeeSats, attemptId: attemptId, tags: tags
        )
    }

    /// Spends the coins the user picked, else those the wallet's coin selection picks, as the review quoted, and never more
    /// than `maxFeeSats` in mining fees: a transaction that would pay more, another amount or from other coins is refused
    /// before it goes out, so the user reviews the payment again.
    private func sendFromSavings(
        address: String,
        sats: UInt64,
        satsPerVbyte: UInt32,
        maxFeeSats: UInt64?,
        attemptId: String,
        choice: PaykitSavingsChoice,
        tags: [String]
    ) async throws -> String {
        guard let maxFeeSats else { throw PaykitRailError.notSent("no reviewed fee") }
        // Kept before coin selection, so an app ended before the savings journal holds the send reads as never sent.
        try persist(attemptId, PaykitRailOnchainSend(route: .savings, address: address, sats: sats, startedAt: Self.nowSeconds()))
        let algorithm = await MainActor.run { SettingsViewModel.shared.coinSelectionAlgorithm }
        guard !Task.isCancelled else { throw notSent(attemptId, "cancelled") }
        // An earlier payment still open may hold the coins this one needs, so it is the reason, not the coins.
        if await (try? savingsSends.blockingAttempt()) != nil {
            throw notSent(attemptId, PaykitPaymentRefusal.earlierSendOpen.rawValue)
        }
        // The wallet reads a picked coin's value itself, and a send of everything takes no coins to pick.
        var utxos = choice.coins?.map(\.utxo)
        do {
            if utxos == nil, !choice.sendMax {
                utxos = try await lightning.selectUtxosWithAlgorithm(
                    targetAmountSats: sats, satsPerVbyte: satsPerVbyte, coinSelectionAlgorythm: algorithm, utxos: nil
                )
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                throw notSent(attemptId, "cancelled")
            }
            Logger.warn("No inputs selected for a Paykit savings payment: \(error)", context: "PaykitRails")
            throw notSent(attemptId, "no inputs selected")
        }
        // The awaits above may outlast the payment; a cancelled one sends nothing.
        guard !Task.isCancelled else { throw notSent(attemptId, "cancelled") }
        let requestId = Self.requestId(attemptId)
        let result: OnchainSendResult
        do {
            result = try await savingsSends.send(
                using: savingsNode,
                address: address,
                amountSats: sats,
                satsPerVbyte: satsPerVbyte,
                utxosToSpend: utxos,
                isMaxAmount: choice.sendMax,
                requestId: requestId,
                followupContext: OnchainSendFollowupContext(
                    feeSats: 0, feeRate: satsPerVbyte, tags: tags, contact: nil, createdAt: Self.nowSeconds()
                ),
                approvedMiningFeeSats: maxFeeSats,
                // A payment cancelled while its transaction was prepared stops before the broadcast.
                beforeBroadcastAttempt: { try PaykitRailCancellation.check() },
                beforeSubmission: PaykitRailCancellation.submissionCheck(),
                // Kept before the broadcast, so a crash after it resolves by this txid.
                onPrepared: { [sends] txid in
                    guard sends.update(attemptId, { $0.candidateTxid = txid }) else { throw PaykitRailError.notSent("send record unavailable") }
                },
                onPreDispatchFailure: { _ in }
            )
        } catch let OnchainSendAttemptError.preDispatch(error as SparkFundingChanged) {
            // Kept so the user can review the payment again at the fee it takes.
            sends.update(attemptId) { $0.refusedFeeSats = error.preparedFeeSats }
            throw notSent(attemptId, Self.feeAboveReviewed)
        } catch let error where PaykitRailCancellation.stoppedBeforeDispatch(error) {
            throw notSent(attemptId, "cancelled")
        } catch OnchainSendAttemptError.preDispatch {
            throw notSent(attemptId, "on-chain send not prepared")
        } catch OnchainSendAttemptError.blocked {
            throw notSent(attemptId, PaykitPaymentRefusal.earlierSendOpen.rawValue)
        }
        switch result {
        case let .accepted(txid):
            // Nothing of the payment waits for it, and one that fails changes nothing.
            if let lookAtSavings {
                Task { await lookAtSavings() }
            }
            await settleSavingsSend(attemptId: attemptId, requestId: requestId, txid: txid)
            return txid
        case let .unknown(txid), let .rejected(txid, _):
            sends.update(attemptId) { $0.candidateTxid = txid }
            throw PaykitRailInDoubt()
        }
    }

    func sendSigned(_ transaction: PaykitSignedTransaction, address: String, sats: UInt64, attemptId: String) async throws -> String {
        // One transaction pays once, so the payment it was first broadcast for is the one it settles.
        guard !sends.holds(signedTxid: transaction.txid) else { throw PaykitRailError.notSent("transaction of another payment") }
        try persist(attemptId, PaykitRailOnchainSend(route: .signed, address: address, sats: sats, startedAt: Self.nowSeconds()))
        let (sends, checkRequest) = (sends, PaykitRailCancellation.submissionCheck())
        do {
            try PaykitRailCancellation.check()
            try await signedSends.broadcast(transaction.bytes) {
                try checkRequest()
                // Kept right before the broadcast, so a crash after it resolves by this txid and one before it reads as unsent.
                guard sends.update(attemptId, { $0.candidateTxid = transaction.txid }) else {
                    throw PaykitRailError.notSent("send record unavailable")
                }
            }
        } catch {
            if PaykitRailCancellation.stoppedBeforeDispatch(error) {
                throw notSent(attemptId, "cancelled")
            }
            // Counts only once it is kept, without the transaction: that one may still pay a later payment, and settles it alone.
            let isRefused = transaction.wasHandedOver != true && error.isRefusalOfTheOnlyBroadcast() && sends.update(attemptId) {
                $0.notSent = true
                $0.candidateTxid = nil
            }
            guard isRefused || Self.neverBroadcast(error) else { throw PaykitRailInDoubt() }
            Logger.warn("A signed Paykit payment was not broadcast: \(error)", context: "PaykitRails")
            throw notSent(attemptId, "signed transaction not broadcast")
        }
        sends.update(attemptId) { $0.txid = transaction.txid }
        return transaction.txid
    }

    /// Whether a broadcast's error proves that no server got the transaction: stopped before it, not a transaction, or no
    /// server reached.
    static func neverBroadcast(_ error: Error) -> Bool {
        let underlying = (error as? AppError)?.underlyingError ?? error
        return underlying is PreparedOnchainSendNotSubmitted || error.isDefiniteHardwarePreBroadcastFailure()
            || error.isDefiniteElectrumConnectFailure()
    }

    private func settleSavingsSend(attemptId: String, requestId: OnchainSendRequestID, txid: String) async {
        sends.update(attemptId) { $0.txid = txid }
        // Saving the activity ends the attempt's follow-up, which otherwise holds every later savings send. One that fails
        // here is retried at the next launch and on each observed transaction (`resolveAcceptedRequestSend(walletId:)`).
        do {
            try await savingsSends.resumeAcceptedRequestSend(requestId: requestId, txid: txid, onlyIfIncomplete: true)
        } catch {
            Logger.warn("Could not save the Paykit on-chain send's activity yet: \(error)", context: "PaykitRails")
        }
    }

    private func sendThroughSpark(
        address: String, sats: UInt64, maxFeeSats: UInt64?, attemptId: String, tags: [String]
    ) async throws -> String {
        // Spark keeps this key as the withdrawal's id, so its close names this send and no other.
        let withdrawalKey = UUID().uuidString.lowercased()
        try persist(attemptId, PaykitRailOnchainSend(
            route: .spark, address: address, sats: sats, startedAt: Self.nowSeconds(), withdrawalKey: withdrawalKey
        ))
        let sent: String
        do {
            // A payment cancelled during the quote stops before Spark sends.
            sent = try await SparkManager.shared.withdraw(
                to: address, amountSats: sats, contact: nil, tags: tags, maxFeeSats: maxFeeSats, idempotencyKey: withdrawalKey,
                beforeSend: { try beginSparkSend(attemptId) }
            )
        } catch {
            guard let reason = Self.sparkRefusal(error) else { throw PaykitRailInDoubt() }
            throw notSent(attemptId, reason)
        }
        // Spark returns its payment id while it gives no txid yet; the journal settles it later.
        guard Self.isTxid(sent) else { throw PaykitRailInDoubt() }
        sends.update(attemptId) { $0.txid = sent }
        return sent
    }

    /// Runs right before Spark sends. A record that can't be saved stops the send, as it would read as never sent.
    func beginSparkSend(_ attemptId: String) throws {
        try PaykitRailCancellation.check()
        guard sends.update(attemptId, { $0.isSubmitted = true }) else { throw PaykitRailError.notSent("send record unavailable") }
    }

    /// Why a Spark withdrawal that ended in `error` paid nothing, or nil when it may still pay: Spark refuses one that
    /// never left as `SparkWithdrawalNotSent`, while any other answer, such as one still pending, can still go out. That
    /// one is in doubt, so the journal settles it and the same payment is never sent again.
    static func sparkRefusal(_ error: Error) -> String? {
        guard let refused = error as? SparkWithdrawalNotSent else { return nil }
        if PaykitRailCancellation.stoppedBeforeDispatch(refused) {
            return "cancelled"
        }
        if refused.underlying is SparkWithdrawalFeeIncreased {
            return feeAboveReviewed
        }
        return SparkManager.isShortBalance(refused.underlying) ? PaykitPaymentRefusal.routeChanged.rawValue : "spark withdrawal refused"
    }

    private func sendThroughSwap(
        address: String, sats: UInt64, provider: String, maxFeeSats: UInt64?, attemptId: String, tags: [String]
    ) async throws -> String {
        guard swaps.isEnabled() else {
            throw PaykitRailError.notSent(PaykitPaymentRefusal.routeChanged.rawValue)
        }
        // Kept before the quote is committed, and again with its swap before the hold invoice is paid, so a crash in between
        // reads as unsent: only that invoice's payment moves money.
        var send = PaykitRailOnchainSend(route: .swap, address: address, sats: sats, startedAt: Self.nowSeconds())
        try persist(attemptId, send)
        let quote = try await swapQuote(address: address, sats: sats, provider: provider, attemptId: attemptId)
        guard maxFeeSats.map({ PubkySwapsRouteService.reviewedFeeSats(sats: sats, debitSats: quote.debitSat) <= $0 }) ?? true else {
            throw notSent(attemptId, Self.feeAboveReviewed)
        }
        // The hold invoice's routing fee is part of the reviewed fee: it may spend what the swap's own fee leaves of it.
        let routingLimitSats = maxFeeSats.map { $0 - (quote.debitSat - sats) }
        let payment: PubkySwapRoutePayment
        do {
            try Task.checkCancellation()
            payment = try await swaps.commit(quote.quoteId)
        } catch {
            if error is CancellationError || Task.isCancelled {
                throw notSent(attemptId, "cancelled")
            }
            Logger.warn("No Pubky Swaps route for a Paykit payment: \(error)", context: "PaykitRails")
            throw notSent(attemptId, "no swap route")
        }
        // The committed swap is paid only through its hold invoice, so a payment cancelled now leaves it to expire.
        guard !Task.isCancelled else { throw notSent(attemptId, "cancelled") }
        guard payment.deliveredSat == sats, OnchainAddress.isSame(payment.destinationAddress, address) else {
            throw notSent(attemptId, "swap pays another amount or address")
        }
        send.swapId = payment.swapId
        let holdHash = paymentHash(bolt11: payment.invoice)
        send.holdHash = holdHash
        try persist(attemptId, send)
        // The activity lists a swap by its hold payment.
        try await tagged(holdHash == nil ? [] : tags, holdHash ?? "") { keepTags in
            do {
                try await swaps.payHoldInvoice(payment.invoice, routingLimitSats, keepTags)
            } catch {
                let isCancelled = PaykitRailCancellation.stoppedBeforeDispatch(error)
                guard isCancelled || Self.sentNothing(error) else { throw error }
                throw notSent(attemptId, isCancelled ? "cancelled" : "swap hold invoice refused")
            }
        }
        // The claim can take minutes, so the payment answers pending and a later look-up reads the claim's txid.
        let sends = sends
        swaps.claimInBackground(payment.swapId) { txid in
            sends.update(attemptId) { $0.txid = txid }
            PaykitAttemptLookups.shared.attemptMayHaveChanged()
        }
        throw PaykitRailInDoubt()
    }

    private func swapQuote(address: String, sats: UInt64, provider: String, attemptId: String) async throws -> PubkySwapRouteQuote {
        do {
            if let quote = try await swaps.quote(address, sats, spendableSats().lightning, provider) {
                return quote
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                throw notSent(attemptId, "cancelled")
            }
            Logger.warn("The reviewed Pubky Swaps provider gave no quote for a Paykit payment: \(error)", context: "PaykitRails")
        }
        throw notSent(attemptId, PaykitPaymentRefusal.routeChanged.rawValue)
    }

    func onchainSend(attemptId: String) async throws -> PaykitRailOnchainStatus {
        // Only the send's own record proves it never went out: the rail refused it before broadcasting. A missing or
        // unreadable record proves nothing, so the attempt stays pending; the wallet's history is never matched to it.
        let send: PaykitRailOnchainSend
        switch sends.lookup(attemptId) {
        case let .found(found): send = found
        case .missing, .unreadable: return .pending
        }
        if send.notSent == true {
            return .unsent
        }
        if let txid = send.txid {
            return .sent(txid: txid)
        }
        let read: PaykitRailOnchainStatus = switch send.route {
        case .savings: try await savingsStatus(attemptId: attemptId, send: send)
        case .spark: try await sparkStatus(send)
        case .swap: try await swapStatus(send)
        case .signed: try await signedStatus(send)
        }
        return settle(read, readFrom: send, attemptId: attemptId)
    }

    /// Answers a route's read for the send it was read from, and records only a txid it found. A status read never
    /// writes a failure or a refusal: only the send path records that the rail refused a send. A record replaced or
    /// removed since, before the check or before the write, leaves the attempt pending: the new send's own lookup
    /// settles it.
    func settle(_ read: PaykitRailOnchainStatus, readFrom send: PaykitRailOnchainSend, attemptId: String) -> PaykitRailOnchainStatus {
        let status = Self.answer(read, readFrom: send, now: sends.lookup(attemptId))
        guard case let .sent(txid) = status else { return status }
        var isSameSend = false
        sends.update(attemptId) { current in
            guard current.isSameSend(as: send) else { return }
            isSameSend = true
            current.txid = txid
        }
        return isSameSend ? status : .pending
    }

    /// A route's answer counts only for the record it was read from: a fallback that replaced the record meanwhile, such
    /// as a swap after Spark, leaves the attempt pending until a lookup reads the new one.
    static func answer(
        _ status: PaykitRailOnchainStatus, readFrom send: PaykitRailOnchainSend, now: PaykitRailOnchainSends.Lookup
    ) -> PaykitRailOnchainStatus {
        guard case let .found(current) = now, current.isSameSend(as: send) else { return .pending }
        return status
    }

    private func savingsStatus(attemptId: String, send: PaykitRailOnchainSend) async throws -> PaykitRailOnchainStatus {
        let requestId = Self.requestId(attemptId)
        let attempts = savingsSends
        if let txid = try await attempts.acceptedTransactionId(for: requestId) {
            await settleSavingsSend(attemptId: attemptId, requestId: requestId, txid: txid)
            return .sent(txid: txid)
        }
        // The journal holds one attempt; once a later send replaced this one, only its own candidate confirming proves it
        // paid. Anything else stays pending: the wallet's send history is never matched to an attempt.
        let isReplaced = try await !attempts.hasAttempt(for: requestId)
        guard isReplaced else { return .pending }
        // No candidate was kept, and one is kept before any broadcast: the app ended before the transaction was prepared.
        guard let candidate = send.candidateTxid else { return .unsent }
        guard let payments = await onchainReads.payments() else { return .pending }
        if let confirmed = ([candidate] + (send.retriedTxids ?? [])).first(where: { Self.confirmedAt(payments, txid: $0) != nil }) {
            return .sent(txid: confirmed)
        }
        return await Self.releaseEnded(send, payments: payments, inputs: onchainReads.inputs) ? .unsent : .pending
    }

    /// Whether the user canceled the send and a transaction that is none of its candidates, the release or another one,
    /// confirmed with one of its coins, so no candidate can confirm any more. Until it confirms, one still can.
    static func releaseEnded(
        _ send: PaykitRailOnchainSend, payments: [LDKNode.PaymentDetails], inputs: (_ txid: String) async -> [OnchainSendInput]?
    ) async -> Bool {
        guard send.released == true else { return false }
        if let releaseTxid = send.releaseTxid, confirmedAt(payments, txid: releaseTxid) != nil {
            return true
        }
        guard let coins = send.releasedInputs, !coins.isEmpty else { return false }
        for payment in payments {
            guard case let .onchain(txid, .confirmed) = payment.kind, let spent = await inputs(txid) else { continue }
            if !Set(coins).isDisjoint(with: spent) {
                return true
            }
        }
        return false
    }

    /// The node never sees a hardware wallet's transaction, so the chain shows whether it went out.
    private func signedStatus(_ send: PaykitRailOnchainSend) async throws -> PaykitRailOnchainStatus {
        // Kept right before the broadcast: without it, nothing reached that.
        guard let txid = send.candidateTxid else { return .unsent }
        return try await signedSends.isOut(send.address, txid) ? .sent(txid: txid) : .pending
    }

    private func swapStatus(_ send: PaykitRailOnchainSend) async throws -> PaykitRailOnchainStatus {
        // Kept before the hold invoice is paid: without it, nothing reached that.
        guard let swapId = send.swapId else { return .unsent }
        return try await Self.swapStatus(
            holdHash: send.holdHash,
            claimTxid: { try await self.swaps.claimTxid(swapId) },
            hold: { try await self.lightningPayment(paymentHash: $0) },
            onHoldFailed: { PubkySwapsRouteService.dropFailedSwap(swapId: swapId) }
        )
    }

    /// A claim with a txid sends the swap, and one bitkit-core failed ends it. With no claim yet, a swap whose hold
    /// payment failed on every rail never paid the provider, so it ends now rather than when the swap's lockup times
    /// out and its background claim stops; a hold still in flight, paid or unreadable waits for the claim. Any other error reading the claim is
    /// thrown,
    /// so the hold is never read without it.
    static func swapStatus(
        holdHash: String?,
        claimTxid: () async throws -> String?,
        hold: (String) async throws -> PaykitRailPayment?,
        onHoldFailed: () -> Void
    ) async throws -> PaykitRailOnchainStatus {
        do {
            if let txid = try await claimTxid() {
                return .sent(txid: txid)
            }
        } catch PubkySwapClaimError.failed {
            return .failed
        }
        guard let holdHash, let payment = try? await hold(holdHash), payment.status == .failed else { return .pending }
        onHoldFailed()
        return .failed
    }

    private func sparkStatus(_ send: PaykitRailOnchainSend) async throws -> PaykitRailOnchainStatus {
        // Kept before Spark sends: without it, the app ended while the withdrawal was still prepared.
        guard send.isSubmitted == true else { return .unsent }
        let attempt = SparkWithdrawalAttempt(address: send.address, amountSats: send.sats)
        if SparkManager.pendingContactWithdrawal?.attempt == attempt {
            return .pending
        }
        if let resolution = await MainActor.run(body: { SparkManager.lastContactWithdrawalResolution }), send.isSettled(by: resolution) {
            // Spark closed this send's own withdrawal without a txid: it never went out.
            return resolution.txId.map { .sent(txid: $0) } ?? .unsent
        }
        // Otherwise pending: the wallet's withdrawals are never matched to an attempt.
        return .pending
    }

    // MARK: Received

    func receivedLightning(paymentHash: String, msats: UInt64) async throws -> UInt64? {
        let ldk = await lightning.listPayments()
        try Task.checkCancellation()
        if let payment = ldk?.first(where: {
            $0.direction == .inbound && $0.status == .succeeded && Self.hash(of: $0.kind)?.caseInsensitiveCompare(paymentHash) == .orderedSame
        }) {
            return (payment.amountMsat ?? 0) >= msats ? payment.latestUpdateTimestamp * 1000 : nil
        }
        let rail: [ChannelFreeRailPayment]?
        do {
            rail = try await lightning.channelFreeRailPayments()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            rail = nil
        }
        try Task.checkCancellation()
        if let payment = rail?.first(where: {
            $0.direction == .inbound && $0.status == .succeeded && $0.paymentHash.caseInsensitiveCompare(paymentHash) == .orderedSame
        }) {
            return payment.amountSats >= PaykitBitcoin.satsRoundedUp(msats: msats) ? payment.timestamp * 1000 : nil
        }
        guard ldk != nil, rail != nil else { throw PaykitRailUnavailable() }
        return nil
    }

    /// The payment hashes, lowercased, the node or the channel-free rail received Lightning payments to. Nil while it can't be
    /// read.
    func receivedPaymentHashes(onRail: Bool) async -> Set<String>? {
        let received = if onRail {
            try? await lightning.channelFreeRailPayments()
                .filter { $0.direction == .inbound && $0.status == .succeeded }
                .map(\.paymentHash)
        } else {
            await lightning.listPayments()?
                .filter { $0.direction == .inbound && $0.status == .succeeded }
                .compactMap { Self.hash(of: $0.kind) }
        }
        return received.map { Set($0.map { $0.lowercased() }) }
    }

    func receivedOnchain(address: String, sats: UInt64) async throws -> PaykitOnchainReceived? {
        // The node's reads ignore cancellation, so it is checked after each.
        let payments = await onchainReads.history()
        try Task.checkCancellation()
        guard let payments else { throw PaykitRailUnavailable() }
        var earlier: [OnchainPart] = []
        var hasUnreadable = false
        for block in Self.confirmedBlocks(payments) {
            var parts: [OnchainPart] = []
            for txid in block.txids {
                let outputs = await onchainReads.outputs(txid)
                try Task.checkCancellation()
                guard let outputs else {
                    hasUnreadable = true
                    continue
                }
                let paid = Self.paidSats(outputs, to: address)
                if paid > 0 {
                    parts.append(OnchainPart(txid: txid, sats: paid))
                }
            }
            if Self.total(earlier + parts) >= sats {
                let needed = Self.needed(sats, earlier: earlier, last: parts)
                return PaykitOnchainReceived(confirmedAtMs: block.confirmedAt * 1000, txids: needed.map(\.txid))
            }
            earlier += parts
        }
        guard !hasUnreadable else { throw PaykitRailUnavailable() }
        return nil
    }

    func lookForOnchain(address: String, attemptId: String, isWalletOpen: @escaping @Sendable () -> Bool) {
        guard let lookAtSavings, lookedFor.withLock({ $0.insert(attemptId).inserted }) else { return }
        Task {
            guard await !seesUnconfirmed(address: address), isWalletOpen() else { return }
            await lookAtSavings()
        }
    }

    /// Whether the wallet sees a payment to `address` that only waits for its block, which no look brings sooner.
    private func seesUnconfirmed(address: String) async -> Bool {
        for payment in await onchainReads.history() ?? [] where payment.direction == .inbound {
            guard case let .onchain(txid, .unconfirmed) = payment.kind, let outputs = await onchainReads.outputs(txid) else { continue }
            if Self.paidSats(outputs, to: address) > 0 {
                return true
            }
        }
        return false
    }

    /// What one transaction paid to a request's address.
    private struct OnchainPart: Equatable {
        let txid: String
        let sats: UInt64

        static func isSmaller(_ one: OnchainPart, _ other: OnchainPart) -> Bool {
            (one.sats, one.txid) < (other.sats, other.txid)
        }

        static func isLarger(_ one: OnchainPart, _ other: OnchainPart) -> Bool {
            one.sats == other.sats ? one.txid < other.txid : one.sats > other.sats
        }
    }

    private static func total(_ parts: [OnchainPart]) -> UInt64 {
        parts.reduce(0) { $0.saturatingAdd($1.sats) }
    }

    /// The payments that covered `sats`, the same ones each time and none it doesn't need. Of `last`, the block that
    /// reached it, that is the smallest one that covers what the `earlier` blocks left open, else its largest ones.
    private static func needed(_ sats: UInt64, earlier: [OnchainPart], last: [OnchainPart]) -> [OnchainPart] {
        let missing = sats - total(earlier)
        var reached: [OnchainPart] = []
        if let one = last.sorted(by: OnchainPart.isSmaller).first(where: { $0.sats >= missing }) {
            reached = [one]
        } else {
            for part in last.sorted(by: OnchainPart.isLarger) where total(reached) < missing {
                reached.append(part)
            }
        }
        var surplus = total(earlier + reached) - sats
        var kept = earlier
        for part in earlier.sorted(by: OnchainPart.isSmaller) where part.sats <= surplus {
            surplus -= part.sats
            kept.removeAll { $0 == part }
        }
        return kept + reached
    }

    // MARK: Helpers

    enum LookedUp: Equatable {
        case found(PaykitRailPayment)
        case unknown
        /// The rail could not list its payments, so one it holds may be live.
        case unavailable

        var payment: PaykitRailPayment? {
            guard case let .found(payment) = self else { return nil }
            return payment
        }
    }

    /// One outcome from both rails, since an invoice retried on the other rail is listed by each. A settled payment is
    /// settled whichever rail paid it; then a pending attempt on either rail wins, then a rail that can't list (thrown),
    /// so a failure is final only once neither rail may still pay. Of the failures, the latest attempt's rail decides.
    static func combined(ldk: LookedUp, rail: LookedUp, latestAttempt: LightningPaymentRail?) throws -> LookedUp {
        for state in [ldk, rail] where state.payment?.status == .succeeded {
            return state
        }
        if let pending = [ldk, rail].first(where: { $0.payment?.status == .pending }) {
            return pending
        }
        if ldk == .unavailable || rail == .unavailable {
            throw PaykitRailUnavailable()
        }
        let latest: LookedUp? = switch latestAttempt {
        case .ldk: ldk
        case .channelFree: rail
        case nil: nil
        }
        if let latest, latest.payment != nil {
            return latest
        }
        return [ldk, rail].first { $0.payment?.status == .failed } ?? .unknown
    }

    /// Whether a send error proves nothing reached the node or Spark.
    static func sentNothing(_ error: Error) -> Bool {
        if PaykitRailCancellation.stoppedBeforeDispatch(error) {
            return false
        }
        let underlying = (error as? AppError)?.underlyingError ?? error
        switch underlying {
        case is ChannelFreeRailSendRefused, is SendStoppedBeforeSubmission:
            return true
        case let serviceError as CustomServiceError:
            return serviceError == .nodeNotSetup || serviceError == .nodeNotStarted
        case let nodeError as LDKNode.NodeError:
            switch nodeError {
            case .NotRunning, .InvalidInvoice, .InvalidAmount, .PaymentSendingFailed: return true
            default: return false
            }
        default:
            return false
        }
    }

    /// Whether a send was refused for an earlier one of the same invoice, paid or still pending: it sent nothing itself.
    static func isDuplicatePayment(_ error: Error) -> Bool {
        guard case .DuplicatePayment = ((error as? AppError)?.underlyingError ?? error) as? LDKNode.NodeError else { return false }
        return true
    }

    /// The sats the outputs pay to `address`.
    static func paidSats(_ outputs: [LDKNode.TxOutput], to address: String) -> UInt64 {
        outputs.reduce(0) { total, output in
            guard output.value > 0, output.scriptpubkeyAddress.map({ OnchainAddress.isSame($0, address) }) == true else { return total }
            return total.saturatingAdd(UInt64(output.value))
        }
    }

    /// When `txid` confirmed, in Unix seconds, from the wallet's payments; nil while unconfirmed or unknown.
    static func confirmedAt(_ payments: [LDKNode.PaymentDetails], txid: String) -> UInt64? {
        for payment in payments {
            if case let .onchain(paymentTxid, .confirmed(_, _, timestamp)) = payment.kind,
               paymentTxid.caseInsensitiveCompare(txid) == .orderedSame
            {
                return timestamp
            }
        }
        return nil
    }

    /// The blocks that confirmed what the wallet received, in their order, with each transaction once. One it sent, also to
    /// an address of its own, is no payment received.
    static func confirmedBlocks(_ payments: [LDKNode.PaymentDetails]) -> [(confirmedAt: UInt64, txids: [String])] {
        var confirmed: [String: (height: UInt32, at: UInt64)] = [:]
        for payment in payments where payment.direction == .inbound {
            if case let .onchain(txid, .confirmed(_, height, timestamp)) = payment.kind {
                confirmed[txid.lowercased()] = (height, timestamp)
            }
        }
        return Dictionary(grouping: confirmed) { $0.value.height }.sorted { $0.key < $1.key }.map { _, block in
            (block[0].value.at, block.map(\.key).sorted())
        }
    }

    static func requestId(_ attemptId: String) -> OnchainSendRequestID {
        OnchainSendRequestID(paymentRequestId: attemptId, counterparty: requestCounterparty, billingPeriodStartsAt: nil)
    }

    static func isTxid(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy(\.isHexDigit)
    }

    static func invoiceMsats(_ bolt11: String) -> UInt64? {
        (try? LDKNode.Bolt11Invoice.fromStr(invoiceStr: bolt11)).flatMap { $0.amountMilliSatoshis() }
    }

    private static func hash(of kind: LDKNode.PaymentKind) -> String? {
        guard case let .bolt11(hash, _, _, _, _) = kind else { return nil }
        return hash
    }

    private static func preimage(of kind: LDKNode.PaymentKind) -> String? {
        guard case let .bolt11(_, preimage, _, _, _) = kind else { return nil }
        return preimage
    }

    private static func status(_ status: LDKNode.PaymentStatus) -> PaykitRailPayment.Status {
        switch status {
        case .pending: .pending
        case .succeeded: .succeeded
        case .failed: .failed
        }
    }

    private static func nowSeconds() -> UInt64 {
        UInt64(Date().timeIntervalSince1970)
    }

    /// Marks the send's record as refused before anything went out, its proof that the attempt was never sent.
    private func notSent(_ attemptId: String, _ reason: String) -> PaykitRailError {
        sends.update(attemptId) { $0.notSent = true }
        return .notSent(reason)
    }

    private func persist(_ attemptId: String, _ send: PaykitRailOnchainSend) throws {
        do {
            try sends.save(attemptId, send, isWalletOpen: PaykitRailCancellation.isWalletOpen)
        } catch {
            throw PaykitRailError.notSent(PaykitRailCancellation.stoppedBeforeDispatch(error) ? "cancelled" : "send record unavailable")
        }
    }
}

/// The send may have gone out; its outcome comes from a later look-up.
struct PaykitRailInDoubt: Error {}

/// A rail could not list its payments, so the look-up can't tell.
struct PaykitRailUnavailable: Error {}

/// How an on-chain send made for a Paykit attempt went out, kept so its txid can be found after a restart: neither the
/// savings journal (one attempt at a time), Spark's withdrawal journal nor a swap is keyed by the attempt.
struct PaykitRailOnchainSend: Codable, Equatable {
    enum Route: String, Codable {
        case savings, spark, swap
        /// Broadcast as a hardware wallet signed it.
        case signed
    }

    let route: Route
    let address: String
    let sats: UInt64
    let startedAt: UInt64
    var swapId: String?
    /// A swap's hold invoice hash: the Lightning payment the wallet's activity shows for it.
    var holdHash: String?
    var txid: String?
    /// A savings or signed transaction whose broadcast outcome was unknown or refused.
    var candidateTxid: String?
    /// All transactions of a savings send the user sent again, which spend the same coins, so one of them at most confirms.
    var retriedTxids: [String]?
    /// The key this Spark send passed as the withdrawal's id.
    var withdrawalKey: String?
    /// This Spark send left its preparation, so it may have gone out.
    var isSubmitted: Bool?
    /// The rail refused the send before broadcasting anything: the record's proof that it never went out.
    var notSent: Bool?
    /// The mining fee of a savings transaction refused for costing more than the user reviewed.
    var refusedFeeSats: UInt64?
    /// The user released a savings send's inputs back to the wallet, through `releaseTxid` when one was broadcast.
    var released: Bool?
    var releaseTxid: String?
    /// The coins of a released savings send, which every candidate of it spends.
    var releasedInputs: [OnchainSendInput]?

    /// Whether `other` records this same send, perhaps with more learned about it since, rather than one that replaced it.
    func isSameSend(as other: PaykitRailOnchainSend) -> Bool {
        route == other.route && startedAt == other.startedAt && withdrawalKey == other.withdrawalKey && swapId == other.swapId
    }

    /// Whether `resolution` closed this Spark send's own withdrawal, named by the key it sent with; never matched by
    /// address, amount or time.
    func isSettled(by resolution: SparkContactWithdrawalResolution) -> Bool {
        route == .spark && withdrawalKey != nil && resolution.withdrawalKey == withdrawalKey
    }
}

/// How a Pubky Swap's Lightning hold payment shows in the activity: the amount that reached the payee, what the swap
/// cost on top as its fee, and the payment's note instead of the provider's invoice text.
struct PaykitSwapHold: Equatable {
    let deliveredSats: UInt64
    let note: String

    static func live(paymentHash: String) -> PaykitSwapHold? {
        guard let (attemptId, send) = PaykitRailOnchainSends.shared.swap(holdHash: paymentHash) else { return nil }
        let attempt = try? PaykitMethodJournal.live.attempt(attemptId)
        return PaykitSwapHold(deliveredSats: send.sats, note: attempt?.note ?? "")
    }

    /// `activity` with the swap's split: the hold payment's amount is the delivered amount plus the swap's cost.
    func shown(_ activity: LightningActivity) -> LightningActivity {
        var shown = activity
        let delivered = min(deliveredSats, activity.value)
        shown.value = delivered
        shown.fee = (activity.fee ?? 0) + (activity.value - delivered)
        shown.message = note
        return shown
    }
}

/// The attempts' on-chain sends, by attempt ID.
final class PaykitRailOnchainSends: @unchecked Sendable {
    static let key = "paykitRailOnchainSends"
    /// The app's one store: every read-modify-write of the record goes through its lock, so none overwrites another.
    static let shared = PaykitRailOnchainSends()

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    enum Lookup: Equatable {
        case found(PaykitRailOnchainSend)
        case missing
        /// The record is there but can't be read: whether a send began is unknown.
        case unreadable
    }

    func send(_ attemptId: String) -> PaykitRailOnchainSend? {
        lock.withLock { try? load()[attemptId] }
    }

    func lookup(_ attemptId: String) -> Lookup {
        lock.withLock {
            guard let sends = try? load() else { return .unreadable }
            return sends[attemptId].map { .found($0) } ?? .missing
        }
    }

    /// Refuses to write over a record it can't read, which would drop every other attempt's send. Saves nothing, and throws
    /// `PaykitRailCancellation.Stopped`, once the payment's wallet closed: a send can outlast it, and the record be the next
    /// wallet's by then.
    func save(_ attemptId: String, _ send: PaykitRailOnchainSend, isWalletOpen: () -> Bool = { true }) throws {
        try lock.withLock {
            var sends = try load()
            guard isWalletOpen() else { throw PaykitRailCancellation.Stopped() }
            sends[attemptId] = send
            try store(sends)
        }
    }

    /// The swap whose hold invoice has `holdHash`, with its attempt's ID.
    func swap(holdHash: String) -> (attemptId: String, send: PaykitRailOnchainSend)? {
        lock.withLock {
            (try? load())?.first { $0.value.holdHash?.caseInsensitiveCompare(holdHash) == .orderedSame }.map { ($0.key, $0.value) }
        }
    }

    /// Whether a payment was made with the signed transaction `signedTxid`, or may have been. True when the record can't be
    /// read.
    func holds(signedTxid: String) -> Bool {
        lock.withLock {
            guard let sends = try? load() else { return true }
            return sends.values.contains {
                $0.route == .signed && $0.notSent != true && $0.candidateTxid?.caseInsensitiveCompare(signedTxid) == .orderedSame
            }
        }
    }

    /// Returns whether the change was saved.
    @discardableResult
    func update(_ attemptId: String, _ change: (inout PaykitRailOnchainSend) -> Void) -> Bool {
        lock.withLock {
            guard var sends = try? load(), var send = sends[attemptId] else { return false }
            change(&send)
            sends[attemptId] = send
            return (try? store(sends)) != nil
        }
    }

    /// Records that the savings send of `requestId` had its `inputs` released back to the wallet, through `releaseTxid` when
    /// one was broadcast.
    func released(requestId: OnchainSendRequestID, releaseTxid: String?, inputs: [OnchainSendInput]?) {
        defer { PaykitAttemptLookups.shared.attemptMayHaveChanged() }
        lock.withLock {
            guard var sends = try? load(),
                  let attemptId = sends.first(where: {
                      $0.value.route == .savings && PaykitLivePaymentRails.requestId($0.key) == requestId
                  })?.key
            else { return }
            sends[attemptId]?.released = true
            sends[attemptId]?.releaseTxid = releaseTxid
            sends[attemptId]?.releasedInputs = inputs
            try? store(sends)
        }
    }

    /// Records how Spark closed the open withdrawal `resolution` names, so the outcome survives a restart.
    func settle(_ resolution: SparkContactWithdrawalResolution) {
        defer { PaykitAttemptLookups.shared.attemptMayHaveChanged() }
        lock.withLock {
            guard var sends = try? load() else { return }
            guard let (attemptId, send) = sends.first(where: { $0.value.txid == nil && $0.value.isSettled(by: resolution) })
            else { return }
            var settled = send
            if let txId = resolution.txId {
                settled.txid = txId
            } else {
                // Spark closed it without sending: never sent, not failed, so a swap fallback of the same attempt
                // still running reads pending, not failed.
                settled.notSent = true
            }
            sends[attemptId] = settled
            try? store(sends)
        }
    }

    /// Empty when nothing was ever saved; throws when what was saved can't be read.
    private func load() throws -> [String: PaykitRailOnchainSend] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return try JSONDecoder().decode([String: PaykitRailOnchainSend].self, from: data)
    }

    private func store(_ sends: [String: PaykitRailOnchainSend]) throws {
        try defaults.set(JSONEncoder().encode(sends), forKey: Self.key)
    }
}

/// What `PaykitLivePaymentRails` reads on-chain: the node's payments, and a transaction's outputs and inputs.
struct PaykitOnchainReads: Sendable {
    var payments: @Sendable () async -> [LDKNode.PaymentDetails]?
    var outputs: @Sendable (_ txid: String) async -> [LDKNode.TxOutput]?
    var inputs: @Sendable (_ txid: String) async -> [OnchainSendInput]? = { _ in nil }
    /// Whether the node ever synced on-chain, without which its list is empty whatever it paid or received.
    var hasSynced: @Sendable () async -> Bool = { true }
    /// Whether Spark or the activity, a hardware wallet's too, shows a payment to `address`. Throws while neither can tell.
    var hasSentElsewhere: @Sendable (_ address: String) async throws -> Bool = { _ in false }
    /// Whether what Spark paid before the wallet was restored can be missing from every list here.
    var mayLackWithdrawals: @Sendable () async -> Bool = { false }
    /// Whether a transaction in a block or the mempool ever paid `address`. Throws while the chain can't be asked.
    var isUsed: @Sendable (_ address: String) async throws -> Bool = { _ in false }
    /// How long `isUsed` may take, well below the 30 seconds Paykit waits for a payment method.
    var lookupTimeout: Duration = .seconds(10)

    static func live(_ lightning: LightningService) -> Self {
        Self(
            payments: { await lightning.listPayments() },
            outputs: { await lightning.getTransactionDetails(txid: $0, walletIndex: lightning.currentWalletIndex)?.outputs },
            inputs: {
                await lightning.getTransactionDetails(txid: $0, walletIndex: lightning.currentWalletIndex)?.inputs
                    .map { OnchainSendInput(txid: $0.txid, vout: $0.vout) }
            },
            hasSynced: { await lightning.hasSyncedOnchain() },
            hasSentElsewhere: { address in
                if try await CoreService.shared.activity.hasSentOnchain(to: address) {
                    return true
                }
                // Read before the list, which a sync completes.
                let isSparkUnread = await lightning.isSparkHistoryUnread()
                return try await hasWithdrawn(SparkManager.shared.hasWithdrawn(to: address), isSparkUnread: isSparkUnread)
            },
            mayLackWithdrawals: { await lightning.mayLackSparkPayments() },
            isUsed: { address in
                try await OnChainHwService.shared.getAddressInfo(
                    address: address, electrumUrl: OnChainHwService.getElectrumUrl(), network: OnChainHwService.appDefaultCoinType
                ).transfers > 0
            }
        )
    }

    /// The node's payments; nil while it can't tell them.
    func history() async -> [LDKNode.PaymentDetails]? {
        guard await hasSynced() else { return nil }
        return await payments()
    }

    /// What Spark's answer says of a payment to an address. One it doesn't list isn't there, nor does a payment from
    /// savings wait for a Spark that can't be asked, unless the wallet was restored and never read Spark's list since:
    /// then nothing else may know of the payment.
    static func hasWithdrawn(_ answer: Bool?, isSparkUnread: Bool) throws -> Bool {
        guard answer != true, isSparkUnread else { return answer == true }
        throw PaykitRailUnavailable()
    }
}

/// How `PaykitLivePaymentRails.invoice` asks an LNURL-pay endpoint.
struct PaykitLnurlPay: Sendable {
    struct NotPayable: Error {}

    var decode: @Sendable (_ lnurl: String) async throws -> BitkitCore.Scanner
    var invoice: @Sendable (_ data: LnurlPayData, _ amountMsats: UInt64, _ comment: String?) async throws -> String
    var limit = LnurlHelper.invoiceLimit
    var detailsLimit = LnurlHelper.detailsLimit

    static let live = Self(
        decode: { try await BitkitCore.decode(invoice: $0) },
        invoice: { try await getLnurlInvoiceForPayData(data: $0, amountMsats: $1, comment: $2) }
    )

    func limits(_ lnurl: String) async throws -> PaykitLnurlLimits {
        let scanned = try await LnurlHelper.answer(within: detailsLimit) { try await decode(lnurl) }
        guard case let .lnurlPay(data) = scanned else { throw NotPayable() }
        return PaykitLnurlLimits(minMsats: data.minSendable, maxMsats: data.maxSendable)
    }

    /// The invoice `lnurl` gives for exactly `amountMsats`, sent `comment`. An amount outside its limits asks for none.
    func invoice(lnurl: String, amountMsats: UInt64, comment: String?) async throws -> String {
        try await LnurlHelper.answer(within: limit) { try await fetchInvoice(lnurl: lnurl, amountMsats: amountMsats, comment: comment) }
    }

    private func fetchInvoice(lnurl: String, amountMsats: UInt64, comment: String?) async throws -> String {
        guard case let .lnurlPay(data) = try await decode(lnurl) else { throw NotPayable() }
        let limits = PaykitLnurlLimits(minMsats: data.minSendable, maxMsats: data.maxSendable)
        if let refusal = limits.refusal(amountMsats: amountMsats) {
            throw PaykitSendRefused(refusal, minimumSats: limits.minimumSats)
        }
        // Nobody waits for the invoice once its time is over.
        try Task.checkCancellation()
        do {
            let bolt11 = try await invoice(data, amountMsats, comment)
            guard PaykitLivePaymentRails.invoiceMsats(bolt11) == amountMsats else { throw PaykitSendRefused(.invoiceAmountDiffers) }
            return bolt11
        } catch LnurlError.AmountMismatch {
            throw PaykitSendRefused(.invoiceAmountDiffers)
        }
    }
}

/// How `PaykitLivePaymentRails` keeps the tags of a Lightning payment until the activity lists it.
struct PaykitPaymentTags: Sendable {
    /// Answers what was kept for the payment hash before.
    var save: @Sendable (_ tags: [String], _ paymentHash: String) -> BitkitCore.PreActivityMetadata?
    /// Puts back what `save` answered.
    var restore: @Sendable (_ earlier: BitkitCore.PreActivityMetadata?, _ paymentHash: String) async -> Void

    static let live = Self(
        save: { tags, paymentHash in
            do {
                return try CoreService.shared.activity.replacePreActivityMetadata(BitkitCore.PreActivityMetadata(
                    walletId: WalletScope.default, paymentId: paymentHash, tags: tags, paymentHash: paymentHash, txId: nil, address: nil,
                    isReceive: false, feeRate: 0, isTransfer: false, channelId: nil, createdAt: UInt64(Date().timeIntervalSince1970)
                ))
            } catch {
                Logger.warn("A Paykit payment's tags could not be saved: \(error)", context: "PaykitRails")
                return nil
            }
        },
        restore: { earlier, paymentHash in
            let activity = CoreService.shared.activity
            do {
                if let earlier {
                    try await activity.addPreActivityMetadata(earlier)
                } else {
                    try await activity.deletePreActivityMetadata(paymentId: paymentHash)
                }
            } catch {
                Logger.warn("The tags of a Paykit payment that wasn't made could not be taken back: \(error)", context: "PaykitRails")
            }
        }
    )
}

/// How `PaykitLivePaymentRails` pays an address from spending through a Pubky Swap.
struct PaykitSwaps: Sendable {
    var isEnabled: @Sendable () -> Bool
    /// Asks only `provider`, or without one every provider of the user.
    var quote: @Sendable (_ address: String, _ sats: UInt64, _ lightningSats: UInt64, _ provider: String?) async throws -> PubkySwapRouteQuote?
    /// Moves no money: the swap is paid only through the hold invoice this returns.
    var commit: @Sendable (_ quoteId: String) async throws -> PubkySwapRoutePayment
    /// Runs `onAdmitted` right before the payment goes out.
    var payHoldInvoice: @Sendable (_ bolt11: String, _ maxFeeSats: UInt64?, _ onAdmitted: @escaping @Sendable () -> Void) async throws -> Void
    var claimTxid: @Sendable (_ swapId: String) async throws -> String?
    var claimInBackground: @Sendable (_ swapId: String, _ onClaimed: @escaping @Sendable (_ txid: String) -> Void) -> Void

    static func live(_ lightning: LightningService) -> Self {
        Self(
            isEnabled: { PubkySwapsRouteService.isEnabled },
            quote: { try await PaykitSpendingQuote.swap(address: $0, sats: $1, lightningSats: $2, provider: $3) },
            commit: { try await PubkySwapsRouteService.commit(quoteId: $0) },
            payHoldInvoice: { bolt11, maxFeeSats, onAdmitted in
                _ = try await lightning.send(
                    bolt11: bolt11, params: maxFeeSats.map(PubkySwapsRouteService.routeParameters),
                    recheckBeforeSubmission: { try PaykitRailCancellation.check() },
                    beforeSubmission: PaykitRailCancellation.submissionCheck(),
                    onAdmitted: { _ in onAdmitted() }
                )
            },
            claimTxid: { try await PubkySwapsRouteService.claimTxid(swapId: $0) },
            claimInBackground: { swapId, onClaimed in
                PubkySwapsRouteService.inBackground {
                    guard let txid = try? await PubkySwapsRouteService.awaitClaim(swapId: swapId) else { return }
                    onClaimed(txid)
                }
            }
        )
    }
}

/// How `PaykitLivePaymentRails.sendSigned` broadcasts a hardware wallet's transaction and finds it again.
struct PaykitSignedSends: Sendable {
    /// Runs `beforeDispatch` as its last step before the broadcast, which doesn't happen when that throws.
    var broadcast: @Sendable (_ bytes: String, _ beforeDispatch: @escaping @MainActor @Sendable () async throws -> Void) async throws -> Void
    /// Whether the transaction `txid`, which pays `address`, is in the mempool or a block.
    var isOut: @Sendable (_ address: String, _ txid: String) async throws -> Bool

    static let live = Self(
        broadcast: { bytes, beforeDispatch in
            _ = try await OnChainHwService.shared.broadcastRawTx(
                serializedTx: bytes, electrumUrl: OnChainHwService.getElectrumUrl(), beforeDispatch: beforeDispatch
            )
        },
        isOut: { address, txid in
            let unspent = try? await OnChainHwService.shared.getAddressInfo(
                address: address, electrumUrl: OnChainHwService.getElectrumUrl(), network: OnChainHwService.appDefaultCoinType
            ).utxos
            if unspent?.contains(where: { $0.txid.caseInsensitiveCompare(txid) == .orderedSame }) == true {
                return true
            }
            // The payee may have spent it already, or the server is out of reach.
            guard let network = SparkManager.exitNetwork else { return false }
            return try await EsploraSparkExitChain.network(network).isKnown(txid: txid)
        }
    )
}

/// The one cancellation rule every rail follows: each send runs `check` as its last step before it submits, and a send
/// that stopped there sent nothing, so its payment fails as cancelled, also when its wallet closed, or as its request's that
/// can't be paid any more.
enum PaykitRailCancellation {
    struct Stopped: Error {}

    /// The request the running payment pays, set for the payment's task; nil for a payment of none.
    @TaskLocal static var request: PaykitReviewedRequest?
    /// Whether the Paykit wallet that asked for the running payment is still open, set as `request` is. Paykit stops waiting
    /// for a payment after a while, so its wallet can close, and another open, before the payment is handed over.
    @TaskLocal static var isWalletOpen: @Sendable () -> Bool = { true }

    static func check() throws {
        if Task.isCancelled || request?.refusal != nil || !isWalletOpen() {
            throw Stopped()
        }
    }

    /// The check of the running payment's request and wallet for a step outside the payment's task, such as on the node's
    /// queue, where neither is set. It runs right before the submission, as either can end while the send is queued.
    static func submissionCheck() -> @Sendable () throws -> Void {
        let (request, isWalletOpen) = (request, isWalletOpen)
        return {
            if request?.refusal != nil || !isWalletOpen() {
                throw Stopped()
            }
        }
    }

    /// Whether `error` is that check's refusal, or a cancellation, as each rail reports a send that never went out.
    static func stoppedBeforeDispatch(_ error: Error) -> Bool {
        let underlying = (error as? AppError)?.underlyingError ?? error
        switch underlying {
        case is Stopped:
            return true
        case let OnchainSendAttemptError.preDispatch(inner):
            return inner is CancellationError || stoppedBeforeDispatch(inner)
        case let refused as SparkWithdrawalNotSent:
            return refused.underlying is CancellationError || stoppedBeforeDispatch(refused.underlying)
        case let refused as PreparedOnchainSendNotSubmitted:
            return refused.underlying is CancellationError || stoppedBeforeDispatch(refused.underlying)
        default:
            return false
        }
    }
}
