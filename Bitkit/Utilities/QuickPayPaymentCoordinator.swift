import Foundation
import LDKNode

@MainActor
final class QuickPayPaymentCoordinator {
    static let shared = QuickPayPaymentCoordinator()

    struct SessionID: Equatable {
        let presentationID: UUID
        let sendStateGeneration: UUID
        let attempt: Int
    }

    struct Presentation {
        var appendRoute: (SendRoute) -> Void
        var replaceQuickPay: (SendRoute) -> Void
        var addPendingPaymentHash: (String) -> Void
        var routingCacheResetAttempted: Bool
    }

    private final class InFlightOp {
        let invoiceHash: String
        let bolt11: String
        var presentation: Presentation?
        /// The send state that owns the screen in `presentation`: the run that started the payment, or a rescan that
        /// attached to it since.
        var ownerSendStateGeneration: UUID?
        var paymentId: String?
        var dispatched = false
        var emitted = false
        var runActive = false
        var terminalSuccess: Bool?
        var feePaidSats: UInt64?

        init(invoiceHash: String, bolt11: String, presentation: Presentation?) {
            self.invoiceHash = invoiceHash
            self.bolt11 = bolt11
            self.presentation = presentation
        }
    }

    private enum AmbiguousApply {
        case unchanged
        case succeeded
        case duplicateOfSucceededPayment
        case failed
    }

    private let store: QuickPaySpendStore
    /// Submits a BOLT11 payment, running the check it is given right before the payment leaves.
    private let submit: (String, @escaping () throws -> Void) async throws -> String
    private let listRows: () async throws -> [QuickPayReconcileRow]?
    /// Whether an earlier payment from Savings can still reach the person, so that the user has to be asked.
    private let hasEarlierPayment: (OnchainNewPayment) async -> Bool

    private var operations: [String: InFlightOp] = [:]
    private var generation = UUID()
    private var payRequested = false
    private var sessionID: SessionID?
    private var activePresentation: Presentation?
    /// Settlement can remove the ledger entry before dispatch returns its UI result.
    private var currentOperation: InFlightOp?

    var liveSubmittingHashes: Set<String> {
        Set(operations.values.map(\.invoiceHash))
    }

    init(
        store: QuickPaySpendStore = .shared,
        sendBolt11: ((String) async throws -> String)? = nil,
        submit: ((String, @escaping () throws -> Void) async throws -> String)? = nil,
        listRows: (() async throws -> [QuickPayReconcileRow]?)? = nil,
        hasEarlierPayment: @escaping (OnchainNewPayment) async -> Bool = { await EarlierPaymentFlow().hasQuestion(before: $0) }
    ) {
        self.store = store
        self.hasEarlierPayment = hasEarlierPayment
        if let submit {
            self.submit = submit
        } else if let sendBolt11 {
            // A test that fakes only the send runs the check right before it.
            self.submit = { bolt11, beforeSubmission in
                try beforeSubmission()
                return try await sendBolt11(bolt11)
            }
        } else {
            self.submit = { bolt11, beforeSubmission in
                try await String(LightningService.shared.send(bolt11: bolt11, beforeSubmission: beforeSubmission))
            }
        }
        self.listRows = listRows ?? {
            try await Self.reconcileRows(
                records: store.backupSnapshot().records,
                stored: LightningService.shared.storedPayments,
                sparkPayments: { try await LightningService.shared.channelFreeRailPayments() }
            )
        }
    }

    /// Whether a send stopped at its submission check. The LDK send runs that check on `ServiceQueue`, which wraps
    /// what it throws in `AppError`.
    nonisolated static func isStoppedBeforeSubmission(_ error: Error) -> Bool {
        ((error as? AppError)?.underlyingError ?? error) is SendStoppedBeforeSubmission
    }

    /// Spark's payments and what the app stored of the `records`' own. A list Spark can't read throws, so reconciling waits
    /// rather than reading its payments as none.
    static func reconcileRows(
        records: [QuickPayLedgerRecord],
        stored: StoredLightningPayments,
        sparkPayments: () async throws -> [ChannelFreeRailPayment]
    ) async throws -> [QuickPayReconcileRow] {
        let payments = try await sparkPayments()
        var rows = payments.map(QuickPayReconcileRow.init(railPayment:))
        for record in records {
            let hash = record.invoicePaymentHash
            let status: QuickPayReconcileRow.Status
            switch await stored.outcome(paymentHash: hash, sparkPayments: payments) {
            case .paid: status = .succeeded
            case .pending: status = .pending
            case .failed: status = .failed
            case .notKnown, .unavailable: continue
            }
            rows.append(QuickPayReconcileRow(paymentId: hash, invoicePaymentHash: hash, isOutboundBolt11: true, status: status))
        }
        return rows
    }

    /// Whether `sessionID` is the session whose payment this coordinator already started.
    func isAttached(to sessionID: SessionID) -> Bool {
        payRequested && self.sessionID == sessionID
    }

    func hasOpen(_ paymentHash: String) -> Bool {
        guard !paymentHash.isEmpty else { return false }
        return operations[paymentHash] != nil || store.record(matching: paymentHash) != nil
    }

    func detach() {
        generation = UUID()
        payRequested = false
        sessionID = nil
        activePresentation = nil
        currentOperation?.presentation = nil
        currentOperation = nil
        for op in uniqueOps {
            op.presentation = nil
        }
    }

    func pay(
        app: AppViewModel,
        wallet: WalletViewModel,
        settings: SettingsViewModel,
        currency: CurrencyViewModel,
        presentation: Presentation,
        sessionID: SessionID? = nil,
        recoveryOnly: Bool = false
    ) {
        if let sessionID {
            if self.sessionID == sessionID {
                activePresentation = presentation
                currentOperation?.presentation = presentation
                return
            }
            detach()
            self.sessionID = sessionID
        }
        guard !payRequested else { return }
        payRequested = true
        activePresentation = presentation
        let capturedGeneration = generation
        let sendStateGeneration = app.sendStateGeneration
        Task {
            await run(
                generation: capturedGeneration,
                sendStateGeneration: sendStateGeneration,
                app: app,
                wallet: wallet,
                settings: settings,
                currency: currency,
                recoveryOnly: recoveryOnly
            )
        }
    }

    func reconcileOpenPayments() {
        Task {
            let rows = await loadPaymentRows()
            let live = liveSubmittingHashes
            let dispatched = Set(uniqueOps.filter(\.dispatched).map(\.invoiceHash))
            store.reconcile(rows: rows, liveSubmittingHashes: live) { record, match in
                Self.isAttributedFailure(
                    record: record,
                    dispatched: dispatched.contains(record.invoicePaymentHash),
                    paymentId: match.paymentId,
                    paymentHash: match.invoicePaymentHash
                )
            }
        }
    }

    @discardableResult
    func complete(
        paymentId: String?,
        paymentHash: String?,
        success: Bool,
        feePaidMsat: UInt64? = nil
    ) -> QuickPayCompletionOutcome {
        let keys = [paymentId, paymentHash].compactMap { $0 }.filter { !$0.isEmpty }
        guard !keys.isEmpty else { return .none }
        guard let record = keys.compactMap({ store.record(matching: $0) }).first else {
            handleSettled(paymentId: paymentId, paymentHash: paymentHash)
            return .none
        }
        let op = operations[record.invoicePaymentHash] ?? record.paymentId.flatMap { operations[$0] }
        if !success, !Self.isAttributedFailure(
            record: record,
            dispatched: op?.dispatched == true,
            paymentId: paymentId,
            paymentHash: paymentHash
        ) {
            return .none
        }
        let outcome = store.signalCompletion(paymentId: paymentId, paymentHash: paymentHash, success: success)
        if let op {
            op.terminalSuccess = success
            if success {
                op.feePaidSats = (feePaidMsat ?? 0) / 1000
            }
            removeOp(op)
        }
        return outcome
    }

    func handleSettled(paymentId: String?, paymentHash: String?) {
        let keys = [paymentId, paymentHash].compactMap { $0 }.filter { !$0.isEmpty }
        for key in keys {
            if let op = operations[key] {
                removeOp(op)
                return
            }
        }
    }

    static func isHardReject(_ error: Error) -> Bool {
        // Spark refuses only before anything leaves the wallet.
        if error is ChannelFreeRailSendRefused || (error as? AppError)?.underlyingError is ChannelFreeRailSendRefused {
            return true
        }
        guard let nodeError = nodeError(from: error) else {
            return false
        }
        switch nodeError {
        case .InvalidInvoice, .InvalidAmount, .InvalidPaymentHash, .InvalidPaymentId, .InvalidNetwork:
            return true
        default:
            return false
        }
    }

    static func isDuplicatePayment(_ error: Error) -> Bool {
        guard let nodeError = nodeError(from: error) else {
            return false
        }
        if case .DuplicatePayment = nodeError {
            return true
        }
        return false
    }

    /// `ServiceQueue` boxes LDK errors into `AppError`, so production dispatch failures
    /// arrive wrapped; classify on the preserved underlying `NodeError`.
    private static func nodeError(from error: Error) -> NodeError? {
        if let nodeError = error as? NodeError {
            return nodeError
        }
        return (error as? AppError)?.underlyingError as? NodeError
    }

    private func run(
        generation: UUID,
        sendStateGeneration: UUID,
        app: AppViewModel,
        wallet: WalletViewModel,
        settings: SettingsViewModel,
        currency: CurrencyViewModel,
        recoveryOnly: Bool
    ) async {
        guard generation == self.generation, app.sendStateGeneration == sendStateGeneration else { return }

        // LNURL hands out a new invoice per fetch, so there is no submitted payment to observe yet: with QuickPay off, skip the fetch.
        if app.lnurlPayData != nil, !settings.enableQuickpay {
            activePresentation?.replaceQuickPay(PaymentNavigationHelper.confirmRouteAfterQuickPayCap(app: app))
            return
        }

        var bolt11: String?
        do {
            if let lnurlPayData = app.lnurlPayData {
                wallet.sendAmountSats = lnurlPayData.minSendableSat
                bolt11 = try await LnurlHelper.fetchLnurlInvoice(
                    data: lnurlPayData,
                    amountMsats: lnurlPayData.callbackAmountMsats()
                )
            } else if let scannedInvoice = app.scannedLightningInvoice {
                wallet.sendAmountSats = scannedInvoice.amountSatoshis
                bolt11 = scannedInvoice.bolt11
            }
        } catch {
            guard generation == self.generation, app.sendStateGeneration == sendStateGeneration,
                  let presentation = activePresentation else { return }
            fail(presentation, error: error, bolt11: nil)
            return
        }

        guard generation == self.generation, app.sendStateGeneration == sendStateGeneration,
              let presentation = activePresentation else { return }
        guard let bolt11 else {
            fail(presentation, error: AppError(message: t("common__error_body"), debugMessage: "No Lightning invoice found"), bolt11: nil)
            return
        }

        let invoiceHash: String
        do {
            invoiceHash = try Bolt11.parse(bolt11).paymentHash
        } catch {
            fail(presentation, error: error, bolt11: bolt11)
            return
        }

        app.beginQuickPay(paymentHash: invoiceHash)

        if let existing = operations[invoiceHash] {
            currentOperation = existing
            existing.presentation = presentation
            existing.ownerSendStateGeneration = sendStateGeneration
            if existing.emitted {
                replayPending(existing)
            } else if !existing.runActive {
                emitPending(existing)
            }
            return
        }

        if store.record(matching: invoiceHash) != nil {
            let op = InFlightOp(invoiceHash: invoiceHash, bolt11: bolt11, presentation: presentation)
            op.dispatched = true
            op.runActive = true
            register(op)
            await settleRecovered(op)
            op.runActive = false
            return
        }

        // Allowed only to replay a payment already tracked: if it is gone by now, the payer reviews it instead. The same
        // holds when the app locked while the invoice was prepared (for example an LNURL fetch) after the screen started.
        if recoveryOnly || app.didLockSinceQuickPayWasChosen {
            app.resetQuickPay()
            presentation.replaceQuickPay(PaymentNavigationHelper.confirmRouteAfterQuickPayCap(app: app))
            return
        }

        // Right before paying: the invoice of an LNURL is fetched above, and a payment can be dropped meanwhile
        let needsQuestion = await hasEarlierPayment(app.newOnchainPayment)
        // The screen can be another one since
        guard generation == self.generation, app.sendStateGeneration == sendStateGeneration,
              let current = activePresentation else { return }
        if needsQuestion || app.didLockSinceQuickPayWasChosen {
            Logger.info("Opening the review: an earlier payment can still go through, or the app locked", context: "QuickPay")
            app.resetQuickPay()
            current.replaceQuickPay(PaymentNavigationHelper.confirmRouteAfterQuickPayCap(app: app))
            return
        }

        let amountSats = wallet.sendAmountSats ?? 0
        let op = InFlightOp(invoiceHash: invoiceHash, bolt11: bolt11, presentation: current)
        op.ownerSendStateGeneration = sendStateGeneration
        op.runActive = true
        register(op)
        defer { op.runActive = false }
        do {
            guard try store.reserveBound(
                paymentHash: invoiceHash,
                amountSats: amountSats,
                enabled: settings.enableQuickpay,
                thresholdUsd: settings.quickpayAmount,
                multiplier: settings.quickpayDailyLimitMultiplier,
                rates: .live(currency),
                keepHashes: liveSubmittingHashes
            ) != nil else {
                if store.record(matching: invoiceHash) != nil {
                    op.dispatched = true
                    await settleRecovered(op)
                    return
                }
                removeOp(op)
                current.replaceQuickPay(PaymentNavigationHelper.confirmRouteAfterQuickPayCap(app: app))
                return
            }
        } catch {
            removeOp(op)
            fail(current, error: error, bolt11: bolt11)
            return
        }

        guard generation == self.generation else {
            store.releaseBound(paymentHash: invoiceHash)
            removeOp(op)
            return
        }

        let beforeSubmission = app.quickPaySubmissionCheck()
        op.dispatched = true
        do {
            let paymentId = try await submit(bolt11, beforeSubmission)
            store.markSubmitted(invoicePaymentHash: invoiceHash, paymentId: paymentId)
            op.paymentId = paymentId
            if !paymentId.isEmpty, paymentId != invoiceHash {
                operations[paymentId] = op
            }
        } catch where Self.isStoppedBeforeSubmission(error) {
            // The app locked while the payment waited to be submitted. Nothing left, so the payer reviews it on the
            // QuickPay screen attached now, and only while the send that attached it still owns the send state.
            let attached = op.presentation
            store.releaseBound(paymentHash: invoiceHash)
            removeOp(op)
            guard let attached, app.sendStateGeneration == op.ownerSendStateGeneration else { return }
            app.resetQuickPay()
            attached.replaceQuickPay(PaymentNavigationHelper.confirmRouteAfterQuickPayCap(app: app))
            return
        } catch {
            await handleDispatchError(error, op: op)
            return
        }

        if op.terminalSuccess == false {
            emitFailure(
                op,
                error: AppError(message: t("wallet__payment_failed_description"), debugMessage: "QuickPay payment failed"),
                routingCacheResetAttempted: (op.presentation ?? current).routingCacheResetAttempted
            )
            return
        }

        if store.record(matching: invoiceHash) == nil || op.terminalSuccess == true {
            applyFee(op, app: app, wallet: wallet)
            emitSuccess(op)
            return
        }

        let attached = op.presentation ?? current
        do {
            let settled = try await wallet.waitForLightningPayment(hash: invoiceHash) { _ in
                self.emitPending(op)
            }
            applyFee(op, app: app, wallet: wallet, feePaidSats: settled.feePaidSats)
            emitSuccess(op, paymentId: String(settled.paymentHash))
        } catch is PaymentTimeoutError {
            emitPending(op)
        } catch {
            emitFailure(
                op,
                error: error,
                routingCacheResetAttempted: (op.presentation ?? attached).routingCacheResetAttempted
            )
        }
    }

    private func handleDispatchError(_ error: Error, op: InFlightOp) async {
        let attached = op.presentation
        if Self.isHardReject(error) {
            store.releaseBound(paymentHash: op.invoiceHash)
            emitFailure(op, error: error, routingCacheResetAttempted: attached?.routingCacheResetAttempted ?? false)
            removeOp(op)
            return
        }

        let rows = await loadPaymentRows()
        let applied: AmbiguousApply = if let record = store.record(matching: op.invoiceHash), let rows {
            applyAmbiguousLookup(
                record: record,
                rows: rows,
                duplicate: Self.isDuplicatePayment(error),
                op: op
            )
        } else {
            .unchanged
        }

        if store.record(matching: op.invoiceHash) != nil {
            op.dispatched = true
            emitPending(op)
            return
        }

        switch applied {
        case .succeeded:
            emitSuccess(op)
        case .duplicateOfSucceededPayment, .failed, .unchanged:
            emitFailure(op, error: error, routingCacheResetAttempted: attached?.routingCacheResetAttempted ?? false)
        }
        removeOp(op)
    }

    private func settleRecovered(_ op: InFlightOp) async {
        let rows = await loadPaymentRows()
        guard let record = store.record(matching: op.invoiceHash) else {
            emitPending(op)
            return
        }
        let match = rows.flatMap { QuickPaySpendStore.ledgerMatch(record: record, rows: $0) }
        switch match?.status {
        case .succeeded:
            _ = complete(paymentId: record.paymentId, paymentHash: op.invoiceHash, success: true)
            emitSuccess(op)
        case .failed:
            let outcome = complete(paymentId: record.paymentId, paymentHash: op.invoiceHash, success: false)
            if outcome.wasQuickPay {
                emitFailure(
                    op,
                    error: AppError(
                        message: t("wallet__payment_failed_description"),
                        debugMessage: "Recovered QuickPay payment failed"
                    ),
                    routingCacheResetAttempted: op.presentation?.routingCacheResetAttempted ?? false
                )
            } else {
                emitPending(op)
            }
        default:
            emitPending(op)
        }
    }

    private func applyAmbiguousLookup(
        record: QuickPayLedgerRecord,
        rows: [QuickPayReconcileRow],
        duplicate: Bool,
        op: InFlightOp
    ) -> AmbiguousApply {
        guard let match = QuickPaySpendStore.ledgerMatch(record: record, rows: rows) else {
            return .unchanged
        }
        switch match.status {
        case .pending:
            return .unchanged
        case .succeeded:
            if duplicate, record.phase == .submitting, record.paymentId == nil {
                store.releaseBound(paymentHash: record.invoicePaymentHash)
                return .duplicateOfSucceededPayment
            }
            store.dropBound(paymentHash: record.invoicePaymentHash)
            return .succeeded
        case .failed:
            let attributed = Self.isAttributedFailure(
                record: record,
                dispatched: op.dispatched,
                paymentId: match.paymentId,
                paymentHash: match.invoicePaymentHash
            )
            guard attributed else { return .unchanged }
            store.releaseBound(paymentHash: record.invoicePaymentHash)
            return .failed
        }
    }

    private func loadPaymentRows() async -> [QuickPayReconcileRow]? {
        do {
            return try await listRows()
        } catch is CancellationError {
            return nil
        } catch {
            Logger.debug("QuickPay payment lookup failed: \(error)", context: "QuickPayPaymentCoordinator")
            return nil
        }
    }

    private static func isAttributedFailure(
        record: QuickPayLedgerRecord,
        dispatched: Bool,
        paymentId: String?,
        paymentHash: String?
    ) -> Bool {
        if let storedId = record.paymentId, storedId == paymentId || storedId == paymentHash {
            return true
        }
        if dispatched, paymentHash == record.invoicePaymentHash || paymentId == record.invoicePaymentHash {
            return true
        }
        if record.paymentId != nil, paymentHash == record.invoicePaymentHash || paymentId == record.invoicePaymentHash {
            return true
        }
        return false
    }

    private func register(_ op: InFlightOp) {
        currentOperation = op
        operations[op.invoiceHash] = op
        if let paymentId = op.paymentId, !paymentId.isEmpty, paymentId != op.invoiceHash {
            operations[paymentId] = op
        }
    }

    private func removeOp(_ op: InFlightOp) {
        operations = operations.filter { $0.value !== op }
    }

    private var uniqueOps: [InFlightOp] {
        var seen = Set<ObjectIdentifier>()
        return operations.values.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Another send that took over meanwhile keeps its own amount.
    private func applyFee(_ op: InFlightOp, app: AppViewModel, wallet: WalletViewModel, feePaidSats: UInt64? = nil) {
        let fee = feePaidSats ?? op.feePaidSats
        guard let fee, app.sendStateGeneration == op.ownerSendStateGeneration, let amountSats = wallet.sendAmountSats else { return }
        wallet.sendAmountSats = QuickPayLimits.amountWithFeeSats(amountSats: amountSats, feePaidSats: fee)
    }

    private func emitPending(_ op: InFlightOp) {
        guard let presentation = op.presentation else { return }
        if op.emitted {
            return
        }
        op.emitted = true
        presentation.addPendingPaymentHash(op.invoiceHash)
        presentation.appendRoute(.pending(paymentHash: op.invoiceHash, retryRoute: .quickpay, paymentRequest: op.bolt11))
    }

    private func replayPending(_ op: InFlightOp) {
        op.presentation?.addPendingPaymentHash(op.invoiceHash)
        op.presentation?.appendRoute(.pending(paymentHash: op.invoiceHash, retryRoute: .quickpay, paymentRequest: op.bolt11))
    }

    private func emitSuccess(_ op: InFlightOp, paymentId: String? = nil) {
        if op.emitted {
            return
        }
        op.emitted = true
        op.presentation?.appendRoute(.success(paymentId: paymentId ?? op.invoiceHash))
        removeOp(op)
    }

    private func emitFailure(_ op: InFlightOp, error: Error, routingCacheResetAttempted: Bool) {
        if op.emitted {
            return
        }
        op.emitted = true
        op.presentation?.appendRoute(.failure(SendFailureContext(
            error: error,
            retryRoute: .quickpay,
            routingCacheResetAttempted: routingCacheResetAttempted,
            paymentRequest: op.bolt11
        )))
        removeOp(op)
    }

    private func fail(_ presentation: Presentation, error: Error, bolt11: String?) {
        presentation.appendRoute(.failure(SendFailureContext(
            error: error,
            retryRoute: .quickpay,
            routingCacheResetAttempted: presentation.routingCacheResetAttempted,
            paymentRequest: bolt11
        )))
    }
}
