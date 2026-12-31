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
        /// Set once this run's own send is admitted, nil before that send began and after it returned or threw.
        var submission: SubmissionMark?
        /// An earlier payment of the invoice failed before this run's send was admitted.
        var earlierPaymentFailed = false
        /// This run's send was refused as a duplicate, so a success of the invoice is another payment's.
        var refusedAsDuplicate = false
        var dispatched = false
        var emitted = false
        var runActive = false
        /// A told failure that is being held against the payments list.
        var failureCheck: Task<Void, Never>?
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
    /// Submits a BOLT11 payment, running the check it is given before the payment leaves and telling it once the send is
    /// admitted, and on which rail.
    private let submit: (String, @escaping () throws -> Void, @escaping (LightningPaymentRail) -> Void) async throws -> String
    private let listRows: () async throws -> [QuickPayReconcileRow]?
    private let reportedPaidFeeSats: (String) -> UInt64?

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
        submit: ((String, @escaping () throws -> Void, @escaping (LightningPaymentRail) -> Void) async throws -> String)? = nil,
        listRows: (() async throws -> [QuickPayReconcileRow]?)? = nil,
        reportedPaidFeeSats: @escaping (String) -> UInt64? = { LightningService.shared.reportedPaidFeeSats(paymentHash: $0) }
    ) {
        self.store = store
        self.reportedPaidFeeSats = reportedPaidFeeSats
        if let submit {
            self.submit = submit
        } else if let sendBolt11 {
            // A test that fakes only the send runs the check and admits it right before it.
            self.submit = { bolt11, beforeSubmission, onAdmitted in
                try beforeSubmission()
                onAdmitted(.ldk)
                return try await sendBolt11(bolt11)
            }
        } else {
            self.submit = { bolt11, beforeSubmission, onAdmitted in
                try await String(LightningService.shared.send(
                    bolt11: bolt11, beforeSubmission: beforeSubmission, onAdmitted: { onAdmitted($0) }
                ))
            }
        }
        self.listRows = listRows ?? {
            try await Self.reconcileRows(
                railPayments: { try await LightningService.shared.channelFreeRailPayments() },
                nodePayments: { await LightningService.shared.listPayments() }
            )
        }
    }

    /// Whether a send stopped at its submission check. The LDK send runs that check on `ServiceQueue`, which wraps
    /// what it throws in `AppError`.
    nonisolated static func isStoppedBeforeSubmission(_ error: Error) -> Bool {
        ((error as? AppError)?.underlyingError ?? error) is SendStoppedBeforeSubmission
    }

    /// Both rails' payments, nil while the node can't list its own, so reconciling waits rather than reading them as none.
    static func reconcileRows(
        railPayments: () async throws -> [ChannelFreeRailPayment],
        nodePayments: () async -> [PaymentDetails]?,
        wasReportedPaid: (String) -> Bool = { LightningService.shared.wasReportedPaid(paymentHash: $0) }
    ) async throws -> [QuickPayReconcileRow]? {
        // A Spark list failure throws, so reconciling waits rather than reading Spark's payments as none.
        let railRows = try await railPayments().map(QuickPayReconcileRow.init(railPayment:))
        guard let ldkRows = await nodePayments()?.map(QuickPayReconcileRow.init) else { return nil }
        // Asked after both lists are read, as they can still show only an earlier attempt of an invoice already reported paid.
        return (ldkRows + railRows).map { row in
            guard row.status == .failed, row.isOutboundBolt11, wasReportedPaid(row.invoicePaymentHash) else { return row }
            var paid = row
            paid.status = .succeeded
            return paid
        }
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

    @discardableResult
    func reconcileAgainstLdk() -> Task<Void, Never> {
        Task {
            let rows = await loadPaymentRows()
            let live = liveSubmittingHashes
            let dispatched = Set(uniqueOps.filter(\.dispatched).map(\.invoiceHash))
            store.reconcile(rows: rows, liveSubmittingHashes: live) { [reportedPaidFeeSats] record, match in
                // The list can still show only an earlier attempt of a payment reported paid since it was read.
                reportedPaidFeeSats(record.invoicePaymentHash) == nil && Self.isAttributedFailure(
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
        var isShownUncounted = false
        // Nothing of this send left yet, so it is an earlier payment's end: a failure doesn't end this one, and a success isn't counted.
        if op?.submission?.isSet == false {
            guard success else {
                op?.earlierPaymentFailed = true
                return .none
            }
            store.releaseBound(paymentHash: record.invoicePaymentHash)
            isShownUncounted = true
        } else if success, op?.refusedAsDuplicate == true {
            store.releaseBound(paymentHash: record.invoicePaymentHash)
            isShownUncounted = true
        }
        if !success, !Self.isAttributedFailure(
            record: record,
            dispatched: op?.dispatched == true,
            paymentId: paymentId,
            paymentHash: paymentHash
        ) {
            return .none
        }
        var outcome = store.signalCompletion(paymentId: paymentId, paymentHash: paymentHash, success: success)
        outcome.isShownUncounted = isShownUncounted
        if let op {
            op.terminalSuccess = success
            if success {
                op.feePaidSats = (feePaidMsat ?? 0) / 1000
            }
            removeOp(op)
        }
        return outcome
    }

    /// A failure told for a payment. A late one of an earlier attempt can't be told from the current one's by what it carries,
    /// so a payment held here is looked up first: one that shows as pending or succeeded isn't ended by it, nor is one tried
    /// anew meanwhile, and `onEnd` isn't called. Payments that can't be read don't speak against the failure.
    @discardableResult
    func completeFailure(
        paymentId: String?,
        paymentHash: String?,
        onEnd: @escaping @MainActor (QuickPayCompletionOutcome) -> Void
    ) -> Task<Void, Never>? {
        let keys = [paymentId, paymentHash].compactMap { $0 }.filter { !$0.isEmpty }
        let record = keys.compactMap { store.record(matching: $0) }.first
        let op = record.flatMap { operations[$0.invoicePaymentHash] ?? $0.paymentId.flatMap { operations[$0] } }
        // Nothing to look up for a payment not held here, or while this send hasn't left yet.
        guard let record, op?.submission?.isSet != false else {
            onEnd(complete(paymentId: paymentId, paymentHash: paymentHash, success: false))
            return nil
        }
        let check = Task {
            let rows = await loadPaymentRows()
            // A success can have been handled while the payments were read.
            guard op?.terminalSuccess != true, !isUnderWay(record, in: rows) else { return }
            // Ended otherwise meanwhile, it has nothing left to settle.
            guard let current = store.record(matching: record.invoicePaymentHash) else {
                onEnd(.none)
                return
            }
            // A newer reservation isn't this failure's, and neither is what the screen shows of it.
            guard current.id == record.id else { return }
            onEnd(complete(paymentId: paymentId, paymentHash: paymentHash, success: false))
        }
        op?.failureCheck = check
        return check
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
            invoiceHash = try String(Bolt11Invoice.fromStr(invoiceStr: bolt11).paymentHash())
        } catch {
            fail(presentation, error: error, bolt11: bolt11)
            return
        }

        app.beginQuickPay(paymentHash: invoiceHash)

        // One that shows as pending, or whose screen is gone, is over once it was reported paid: its record is settled below.
        if let existing = operations[invoiceHash], existing.emitted || !existing.runActive,
           let feeSats = reportedPaidFeeSats(invoiceHash)
        {
            existing.presentation = nil
            existing.ownerSendStateGeneration = nil
            removeOp(existing)
            // Refused as a duplicate, it sent nothing, so the payment isn't counted.
            if existing.refusedAsDuplicate {
                store.releaseBound(paymentHash: invoiceHash)
                let op = InFlightOp(invoiceHash: invoiceHash, bolt11: bolt11, presentation: presentation)
                op.ownerSendStateGeneration = sendStateGeneration
                register(op)
                applyFee(op, app: app, wallet: wallet, feePaidSats: feeSats)
                emitSuccess(op)
                return
            }
        }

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
            op.ownerSendStateGeneration = sendStateGeneration
            op.dispatched = true
            op.runActive = true
            register(op)
            await settleRecovered(op, app: app, wallet: wallet)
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

        guard generation == self.generation else { return }

        let amountSats = wallet.sendAmountSats ?? 0
        let op = InFlightOp(invoiceHash: invoiceHash, bolt11: bolt11, presentation: presentation)
        op.ownerSendStateGeneration = sendStateGeneration
        op.runActive = true
        register(op)
        defer { op.runActive = false }
        // Reported paid already, so nothing would be sent, and a reservation would count the payment twice against the daily limit.
        if let feeSats = reportedPaidFeeSats(invoiceHash) {
            applyFee(op, app: app, wallet: wallet, feePaidSats: feeSats)
            emitSuccess(op)
            return
        }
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
                    await settleRecovered(op, app: app, wallet: wallet)
                    return
                }
                removeOp(op)
                presentation.replaceQuickPay(PaymentNavigationHelper.confirmRouteAfterQuickPayCap(app: app))
                return
            }
        } catch {
            removeOp(op)
            fail(presentation, error: error, bolt11: bolt11)
            return
        }

        guard generation == self.generation else {
            store.releaseBound(paymentHash: invoiceHash)
            removeOp(op)
            return
        }

        let check = app.quickPaySubmissionCheck()
        let submission = SubmissionMark()
        let nodeAdmission = SubmissionMark()
        op.submission = submission
        op.dispatched = true
        do {
            // One refused for an earlier payment of the invoice ends with that payment.
            defer { op.submission = nil }
            let paymentId = try await submit(bolt11, { try check() }, { rail in
                submission.set()
                if rail == .ldk {
                    nodeAdmission.set()
                }
            })
            if submission.isSet {
                store.markSubmitted(invoicePaymentHash: invoiceHash, paymentId: paymentId)
            } else {
                // An earlier payment settled the invoice, so nothing was sent that counts.
                store.releaseBound(paymentHash: invoiceHash)
            }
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
            // The node refuses a repeat before anything leaves, also once admitted. Spark can refuse its retry of an admitted
            // attempt that already went out.
            op.refusedAsDuplicate = Self.isDuplicatePayment(error) && (!submission.isSet || nodeAdmission.isSet)
            await handleDispatchError(error, op: op, app: app, wallet: wallet)
            return
        }

        // A failure told while the payment was sent gets no new event, so it is waited for here.
        await op.failureCheck?.value
        if op.terminalSuccess == false {
            emitFailure(
                op,
                error: AppError(message: t("wallet__payment_failed_description"), debugMessage: "QuickPay payment failed"),
                routingCacheResetAttempted: (op.presentation ?? presentation).routingCacheResetAttempted
            )
            return
        }

        // An earlier payment's fee isn't known yet, so that one is looked up below.
        if op.terminalSuccess == true || (submission.isSet && store.record(matching: invoiceHash) == nil) {
            applyFee(op, app: app, wallet: wallet)
            emitSuccess(op)
            return
        }

        let attached = op.presentation ?? presentation
        do {
            let settled = try await wallet.waitForLightningPayment(hash: invoiceHash) { _ in
                self.emitPending(op)
            }
            applyFee(op, app: app, wallet: wallet, feePaidSats: settled.feePaidSats)
            emitSuccess(op, paymentId: String(settled.paymentHash))
        } catch is PaymentTimeoutError {
            emitPending(op)
        } catch {
            await op.failureCheck?.value
            var isStillUnderWay = false
            if op.terminalSuccess == nil, let record = store.record(matching: invoiceHash) {
                let rows = await loadPaymentRows()
                isStillUnderWay = isUnderWay(record, in: rows)
            }
            if op.terminalSuccess == true {
                applyFee(op, app: app, wallet: wallet)
                emitSuccess(op)
            } else if isStillUnderWay, op.terminalSuccess == nil {
                // A late failure of an earlier attempt: this one's own end resolves the pending screen.
                emitPending(op)
            } else {
                emitFailure(
                    op,
                    error: error,
                    routingCacheResetAttempted: (op.presentation ?? attached).routingCacheResetAttempted
                )
            }
        }
    }

    private func handleDispatchError(_ error: Error, op: InFlightOp, app: AppViewModel, wallet: WalletViewModel) async {
        let attached = op.presentation
        if Self.isHardReject(error) {
            store.releaseBound(paymentHash: op.invoiceHash)
            emitFailure(op, error: error, routingCacheResetAttempted: attached?.routingCacheResetAttempted ?? false)
            removeOp(op)
            return
        }

        var rows = await loadPaymentRows()
        // An earlier payment failed before this send was refused for it, while the list can still show it as pending, so the list
        // is read again. It alone says how the payment stands.
        if op.refusedAsDuplicate, op.earlierPaymentFailed {
            for _ in 1 ... 3 where !isTakenOver(op) && isOpen(op.invoiceHash, in: rows) {
                try? await Task.sleep(for: .milliseconds(500))
                rows = await loadPaymentRows()
            }
        }
        guard !isTakenOver(op) else { return }
        let applied: AmbiguousApply = if let record = store.record(matching: op.invoiceHash), let match = settlingRow(of: record, in: rows) {
            applyAmbiguousLookup(
                record: record,
                match: match,
                duplicate: op.refusedAsDuplicate,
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

        // A success handled while the send or the look-up was under way leaves no record to look up.
        if op.terminalSuccess == true, !op.refusedAsDuplicate {
            applyFee(op, app: app, wallet: wallet)
            emitSuccess(op)
            return
        }

        switch applied {
        case .succeeded:
            applyFee(op, app: app, wallet: wallet, feePaidSats: reportedPaidFeeSats(op.invoiceHash))
            emitSuccess(op)
        case .duplicateOfSucceededPayment, .failed, .unchanged:
            emitFailure(op, error: error, routingCacheResetAttempted: attached?.routingCacheResetAttempted ?? false)
        }
        removeOp(op)
    }

    private func settleRecovered(_ op: InFlightOp, app: AppViewModel, wallet: WalletViewModel) async {
        // Spark can report a payment before its record is settled, while its list still shows an earlier attempt or can't be read.
        if let record = store.record(matching: op.invoiceHash), let feeSats = reportedPaidFeeSats(op.invoiceHash) {
            _ = complete(paymentId: record.paymentId, paymentHash: op.invoiceHash, success: true)
            applyFee(op, app: app, wallet: wallet, feePaidSats: feeSats)
            emitSuccess(op)
            return
        }
        let reserved = store.record(matching: op.invoiceHash)
        let rows = await loadPaymentRows()
        guard !isTakenOver(op) else { return }
        // The end can have arrived while the list was read, and taken the record with it.
        // A payment reported paid beats the failure of an earlier attempt told before it.
        if let success = reportedPaidFeeSats(op.invoiceHash) != nil ? true : op.terminalSuccess {
            if success {
                // That failure gave the amount back to the daily limit.
                if op.terminalSuccess == false, let reserved {
                    store.countAgain(reserved)
                }
                _ = complete(paymentId: op.paymentId, paymentHash: op.invoiceHash, success: true)
                applyFee(op, app: app, wallet: wallet, feePaidSats: reportedPaidFeeSats(op.invoiceHash))
                emitSuccess(op)
            } else {
                emitRecoveredFailure(op)
            }
            return
        }
        guard let record = store.record(matching: op.invoiceHash) else {
            emitPending(op)
            return
        }
        switch settlingRow(of: record, in: rows)?.status {
        case .succeeded:
            _ = complete(paymentId: record.paymentId, paymentHash: op.invoiceHash, success: true)
            emitSuccess(op)
        case .failed:
            let outcome = complete(paymentId: record.paymentId, paymentHash: op.invoiceHash, success: false)
            if outcome.wasQuickPay {
                emitRecoveredFailure(op)
            } else {
                emitPending(op)
            }
        default:
            emitPending(op)
        }
    }

    private func emitRecoveredFailure(_ op: InFlightOp) {
        emitFailure(
            op,
            error: AppError(message: t("wallet__payment_failed_description"), debugMessage: "Recovered QuickPay payment failed"),
            routingCacheResetAttempted: op.presentation?.routingCacheResetAttempted ?? false
        )
    }

    /// The payment that settles `record`: as paid once it was reported so, and else as `rows` have it. Asked after `rows` were read,
    /// as they can be missing, or still show it as pending or only an earlier attempt that failed.
    private func settlingRow(of record: QuickPayLedgerRecord, in rows: [QuickPayReconcileRow]?) -> QuickPayReconcileRow? {
        guard reportedPaidFeeSats(record.invoicePaymentHash) == nil else {
            return QuickPayReconcileRow(
                paymentId: record.invoicePaymentHash,
                invoicePaymentHash: record.invoicePaymentHash,
                isOutboundBolt11: true,
                status: .succeeded
            )
        }
        return rows.flatMap { QuickPaySpendStore.ledgerMatch(record: record, rows: $0) }
    }

    private func applyAmbiguousLookup(
        record: QuickPayLedgerRecord,
        match: QuickPayReconcileRow,
        duplicate: Bool,
        op: InFlightOp
    ) -> AmbiguousApply {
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

    /// Whether the payment shows as pending or succeeded, so a failure told of it is an earlier attempt's.
    private func isUnderWay(_ record: QuickPayLedgerRecord, in rows: [QuickPayReconcileRow]?) -> Bool {
        guard let row = settlingRow(of: record, in: rows) else { return false }
        return row.status != .failed
    }

    /// Whether the invoice's record is still held as the list shows it pending, or can't be read.
    private func isOpen(_ invoiceHash: String, in rows: [QuickPayReconcileRow]?) -> Bool {
        guard let record = store.record(matching: invoiceHash) else { return false }
        let row = settlingRow(of: record, in: rows)
        return row?.status == .pending || (row == nil && rows == nil)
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

    /// Whether `op` ended while it read the payments and a later operation holds its invoice now, with a reservation and page of
    /// its own.
    private func isTakenOver(_ op: InFlightOp) -> Bool {
        operations[op.invoiceHash].map { $0 !== op } ?? false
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
