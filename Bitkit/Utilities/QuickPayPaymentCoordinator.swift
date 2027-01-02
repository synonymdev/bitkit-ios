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
        /// What this run reserved, which a told failure can have given back.
        var reserved: QuickPayLedgerRecord?

        init(invoiceHash: String, bolt11: String, presentation: Presentation?) {
            self.invoiceHash = invoiceHash
            self.bolt11 = bolt11
            self.presentation = presentation
        }
    }

    /// A payment that stays pending, asked by each later look how it ended.
    private struct LeftPending {
        let record: QuickPayLedgerRecord
        /// Its failure was told already, when the payments couldn't be read or still showed it as under way.
        let isFailureTold: Bool
        let onEnd: @MainActor (QuickPayCompletionOutcome) -> Void
    }

    /// The payments of both rails as far as they can be listed. `unread` are the invoices asked for that a rail which can't list
    /// its own may still be paying, so no failure ends them yet.
    private struct Listing {
        let rows: [QuickPayReconcileRow]
        let unread: Set<String>

        /// The payments to end the one of `invoiceHash` by, nil while they can't tell how it stands.
        func rows(of invoiceHash: String) -> [QuickPayReconcileRow]? {
            unread.contains(invoiceHash) ? nil : rows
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
    private let list: ([String]) async -> Listing
    private let reportedPaidFeeSats: (String) -> UInt64?

    private var operations: [String: InFlightOp] = [:]
    /// By the record's id, so a failure of an earlier reservation never ends a later one of the invoice.
    private var leftPending: [String: LeftPending] = [:]
    /// The look at the payments held here that runs now.
    private var reconciliation: Task<Void, Never>?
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
        if let listRows {
            self.listRows = listRows
            list = { paymentHashes in
                let rows = try? await listRows()
                return Listing(rows: rows ?? [], unread: rows == nil ? Set(paymentHashes) : [])
            }
        } else {
            self.listRows = {
                try await Self.reconcileRows(
                    railPayments: { try await LightningService.shared.channelFreeRailPayments() },
                    nodePayments: { await LightningService.shared.listNodePaymentsKeepingAttempts()?.payments }
                )
            }
            list = { await Self.listing(of: $0, store: store) }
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
        guard let ldkRows = await nodeRows(nodePayments) else { return nil }
        return asReported(ldkRows + railRows, wasReportedPaid: wasReportedPaid)
    }

    /// The node's payments. One it may have sent unsaved is pending, whether the node lists an earlier failure of it or nothing.
    private static func nodeRows(_ nodePayments: () async -> [PaymentDetails]?) async -> [QuickPayReconcileRow]? {
        // Asked before the list is read and after it, as a later list can have ended one, and a later send can have left one.
        let unsavedBefore = LightningService.shared.unsavedLdkSends
        guard let rows = await nodePayments()?.map(QuickPayReconcileRow.init(payment:)) else { return nil }
        let unsaved = unsavedBefore.union(LightningService.shared.unsavedLdkSends)
        let known = rows.filter { !($0.isOutboundBolt11 && $0.status == .failed && unsaved.contains($0.invoicePaymentHash.lowercased())) }
        let listed = Set(known.filter(\.isOutboundBolt11).map { $0.invoicePaymentHash.lowercased() })
        return known + unsaved.subtracting(listed).map {
            QuickPayReconcileRow(paymentId: $0, invoicePaymentHash: $0, isOutboundBolt11: true, status: .pending)
        }
    }

    /// Asked after both lists are read, as they can still show only an earlier attempt of an invoice already reported paid.
    private static func asReported(_ rows: [QuickPayReconcileRow], wasReportedPaid: (String) -> Bool) -> [QuickPayReconcileRow] {
        rows.map { row in
            guard row.status == .failed, row.isOutboundBolt11, wasReportedPaid(row.invoicePaymentHash) else { return row }
            var paid = row
            paid.status = .succeeded
            return paid
        }
    }

    /// A rail that can't list its own payments may still be paying an invoice only where the app keeps a send of it there, or
    /// doesn't know all of that rail's sends, as after a restore. So it doesn't hold back the other rail's failure for nothing.
    private static func listing(of paymentHashes: [String], store: QuickPaySpendStore) async -> Listing {
        let service = LightningService.shared
        // Asked before the lists are read too, as one they show since isn't kept anymore.
        let keptBefore = Set(paymentHashes.filter { mayHaveSend($0, store: store) })
        let railRows = await (try? service.channelFreeRailPayments())?.map(QuickPayReconcileRow.init(railPayment:))
        let nodeRows = await Self.nodeRows { await service.listNodePaymentsKeepingAttempts()?.payments }
        let unread = paymentHashes.filter { hash in
            let mayBeOnRail = service.sparkHistoryUnseededSince != nil || service.hasRailAttempt(paymentHash: hash)
            return (railRows == nil && mayBeOnRail)
                || (nodeRows == nil && service.keptLdkAttempt(paymentHash: hash, asksNode: true) != .clear)
        }
        let rows = asReported((nodeRows ?? []) + (railRows ?? []), wasReportedPaid: { service.wasReportedPaid(paymentHash: $0) })
        guard railRows != nil, nodeRows != nil else { return Listing(rows: rows, unread: Set(unread)) }
        let listed = Set(rows.map { $0.invoicePaymentHash.lowercased() })
        let unsent = paymentHashes.filter { hash in
            !keptBefore.contains(hash) && !listed.contains(hash.lowercased()) && !mayHaveSend(hash, store: store)
        }
        return Listing(rows: rows + unsent.map(QuickPayReconcileRow.init(unsent:)), unread: Set(unread))
    }

    /// Whether either rail keeps a send of the invoice, or its sends aren't all known. That is so for good for a payment that can
    /// be from before a restore, as Spark's list can lack its send.
    private static func mayHaveSend(_ paymentHash: String, store: QuickPaySpendStore) -> Bool {
        let service = LightningService.shared
        if service.sparkHistoryUnseededSince != nil || service.hasRailAttempt(paymentHash: paymentHash)
            || service.railSendHolds[paymentHash.lowercased()] != nil
            || service.keptLdkAttempt(paymentHash: paymentHash, asksNode: true) != .clear
        {
            return true
        }
        guard let restoredAt = service.sparkRestoredAt, let record = store.record(matching: paymentHash) else { return false }
        // It has the day of where it was made, which can be ahead of the day here, but not of the one in the earliest time zone.
        return record.dayKey <= QuickPaySpendStore.dayKey(
            date: Date(timeIntervalSince1970: TimeInterval(restoredAt)), timeZone: TimeZone(secondsFromGMT: 14 * 3600) ?? .current
        )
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

    /// Looks at the payments still held here again: as the node starts, and after a sync of the wallet or of Spark. While one
    /// look runs, none is added, as the next sync asks again.
    @discardableResult
    func reconcileAgainstLdk() -> Task<Void, Never> {
        if let reconciliation {
            return reconciliation
        }
        let look = Task {
            defer { reconciliation = nil }
            let records = store.backupSnapshot().records
            // The others ended otherwise, or were reserved anew since.
            leftPending = leftPending.filter { entry in records.contains { $0.id == entry.key } }
            guard !records.isEmpty else { return }
            // Taken before the payments are read, as those can lack one sent since.
            let open = leftPending.values.filter { !isRunning($0) }
            let listing = await list(records.map(\.invoicePaymentHash))
            for left in open where !isRunning(left) {
                let invoiceHash = left.record.invoicePaymentHash
                endIfSettled(left, op: operations[invoiceHash], rows: listing.rows(of: invoiceHash))
            }
            let live = liveSubmittingHashes.union(listing.unread)
            let dispatched = Set(uniqueOps.filter(\.dispatched).map(\.invoiceHash))
            store.reconcile(rows: listing.rows, liveSubmittingHashes: live) { [reportedPaidFeeSats] record, match in
                // The list can still show only an earlier attempt of a payment reported paid since it was read.
                reportedPaidFeeSats(record.invoicePaymentHash) == nil && (match.isUnsent || Self.isAttributedFailure(
                    record: record,
                    dispatched: dispatched.contains(record.invoicePaymentHash),
                    paymentId: match.paymentId,
                    paymentHash: match.invoicePaymentHash
                ))
            }
        }
        reconciliation = look
        return look
    }

    @discardableResult
    func complete(
        paymentId: String?,
        paymentHash: String?,
        success: Bool,
        feePaidMsat: UInt64? = nil,
        isUnsent: Bool = false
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
        if !success, !isUnsent, !Self.isAttributedFailure(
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
    /// anew meanwhile, and `onEnd` isn't called. One that can't be looked up stays held too. Each later look asks again.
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
            let rows = await paymentRows(of: record.invoicePaymentHash)
            endIfSettled(LeftPending(record: record, isFailureTold: true, onEnd: onEnd), op: op, rows: rows, isToldNow: true)
        }
        op?.failureCheck = check
        return check
    }

    /// Ends a payment once `rows` show how it ended or, with its failure told, no longer show it as under way. Else it stays
    /// pending for the next look, as does one shown as paid while a failure is told.
    private func endIfSettled(_ left: LeftPending, op: InFlightOp?, rows: [QuickPayReconcileRow]?, isToldNow: Bool = false) {
        let record = left.record
        // A success can have been handled while the payments were read.
        guard op?.terminalSuccess != true else { return }
        let match = settlingRow(of: record, in: rows)
        let isPaid = match?.status == .succeeded && !isToldNow
        guard isPaid || match?.status == .failed || (left.isFailureTold && rows != nil && match == nil) else {
            // A failure told while this look ran stays told.
            if left.isFailureTold || leftPending[record.id] == nil {
                leftPending[record.id] = left
            }
            return
        }
        leftPending[record.id] = nil
        // Ended otherwise meanwhile, it has nothing left to settle. A later look tells nothing either, as the invoice can be paid
        // anew by then, without a record here.
        guard let current = store.record(matching: record.invoicePaymentHash) else {
            if isToldNow {
                left.onEnd(.none)
            }
            return
        }
        // A newer reservation isn't this failure's, and neither is what the screen shows of it.
        guard current.id == record.id else { return }
        let feePaidMsat = reportedPaidFeeSats(current.invoicePaymentHash).map { $0 * 1000 } ?? match?.feePaidMsat
        var outcome = complete(
            paymentId: current.paymentId,
            paymentHash: current.invoicePaymentHash,
            success: isPaid,
            feePaidMsat: feePaidMsat,
            isUnsent: match?.isUnsent == true
        )
        outcome.feePaidMsat = feePaidMsat
        left.onEnd(outcome)
    }

    private func isRunning(_ left: LeftPending) -> Bool {
        operations[left.record.invoicePaymentHash]?.runActive == true
    }

    private func makeLeftPending(_ record: QuickPayLedgerRecord, isFailureTold: Bool, app: AppViewModel) -> LeftPending {
        LeftPending(record: record, isFailureTold: isFailureTold) { [weak app] outcome in
            app?.handlePaymentEnd(outcome, paymentId: record.paymentId, paymentHash: record.invoicePaymentHash, reason: nil)
        }
    }

    /// The run of `op` is over. While its payment stays pending, later looks ask how it ended.
    private func endRun(_ op: InFlightOp, app: AppViewModel) {
        op.runActive = false
        guard operations[op.invoiceHash] === op, let record = store.record(matching: op.invoiceHash), leftPending[record.id] == nil else { return }
        leftPending[record.id] = makeLeftPending(record, isFailureTold: false, app: app)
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
            endRun(op, app: app)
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
        defer { endRun(op, app: app) }
        // Reported paid already, so nothing would be sent, and a reservation would count the payment twice against the daily limit.
        if let feeSats = reportedPaidFeeSats(invoiceHash) {
            applyFee(op, app: app, wallet: wallet, feePaidSats: feeSats)
            emitSuccess(op)
            return
        }
        do {
            op.reserved = try store.reserveBound(
                paymentHash: invoiceHash,
                amountSats: amountSats,
                enabled: settings.enableQuickpay,
                thresholdUsd: settings.quickpayAmount,
                multiplier: settings.quickpayDailyLimitMultiplier,
                rates: .live(currency),
                keepHashes: liveSubmittingHashes
            )
            guard op.reserved != nil else {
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
            guard !showReportedPaid(op, app: app, wallet: wallet) else { return }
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
            // Told while the payment couldn't be read or still showed as under way, this failure isn't told again, so it is asked
            // for here.
            if op.terminalSuccess == nil, let record = store.record(matching: invoiceHash) {
                let isFailureTold = !(error is CancellationError)
                let left = leftPending[record.id] ?? makeLeftPending(record, isFailureTold: isFailureTold, app: app)
                await endIfSettled(left, op: op, rows: paymentRows(of: invoiceHash))
            }
            if op.terminalSuccess == true {
                applyFee(op, app: app, wallet: wallet)
                emitSuccess(op)
            } else if op.terminalSuccess == nil, store.record(matching: invoiceHash) != nil {
                // Its amount is still held, so a later look or the payment's own end resolves the pending screen.
                emitPending(op)
            } else if !showReportedPaid(op, app: app, wallet: wallet) {
                emitFailure(
                    op,
                    error: error,
                    routingCacheResetAttempted: (op.presentation ?? attached).routingCacheResetAttempted
                )
            }
        }
    }

    /// Whether the node sent nothing for a reason of its own, and no earlier send of the invoice is kept.
    private static func isRefusedUnsent(_ error: Error, invoiceHash: String) async -> Bool {
        let service = LightningService.shared
        // The app released the node before the invoice reached it or Spark. An earlier send is ruled out only where all of them
        // are known.
        if case .nodeNotSetup = (error as? AppError)?.underlyingError as? CustomServiceError {
            guard service.keptLdkAttempt(paymentHash: invoiceHash, asksNode: false) == .clear,
                  !service.hasRailAttempt(paymentHash: invoiceHash)
            else { return false }
            return await !service.mayLackSparkPayments()
        }
        return switch nodeError(from: error) {
        case .NotRunning: !service.hasLdkAttempt(paymentHash: invoiceHash)
        case .DuplicatePayment: await service.isRefusedAsOwnInvoice(paymentHash: invoiceHash)
        default: false
        }
    }

    private func handleDispatchError(_ error: Error, op: InFlightOp, app: AppViewModel, wallet: WalletViewModel) async {
        let attached = op.presentation
        let isUnsent = await Self.isRefusedUnsent(error, invoiceHash: op.invoiceHash)
        guard !isTakenOver(op) else { return }
        if isUnsent || Self.isHardReject(error) {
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
        let record = store.record(matching: op.invoiceHash)
        let match = record.flatMap { settlingRow(of: $0, in: rows) }
        let applied: AmbiguousApply = if let record, let match {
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

        guard !showReportedPaid(op, app: app, wallet: wallet) else { return }

        switch applied {
        case .succeeded:
            applyFee(op, app: app, wallet: wallet, feePaidSats: reportedPaidFeeSats(op.invoiceHash) ?? match?.feePaidSats)
            emitSuccess(op)
        case .duplicateOfSucceededPayment, .failed, .unchanged:
            emitFailure(op, error: error, routingCacheResetAttempted: attached?.routingCacheResetAttempted ?? false)
        }
        removeOp(op)
    }

    /// Shows `op` as paid where it was reported so after a failure had ended it, and counts it against the daily limit again. A
    /// refused duplicate sent nothing that counts.
    private func showReportedPaid(_ op: InFlightOp, app: AppViewModel, wallet: WalletViewModel) -> Bool {
        guard op.terminalSuccess == false, !op.refusedAsDuplicate, !isTakenOver(op),
              let feeSats = reportedPaidFeeSats(op.invoiceHash) else { return false }
        if let reserved = op.reserved {
            store.countAgain(reserved)
        }
        applyFee(op, app: app, wallet: wallet, feePaidSats: feeSats)
        emitSuccess(op)
        return true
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
        let rows = await paymentRows(of: op.invoiceHash)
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
        let row = settlingRow(of: record, in: rows)
        switch row?.status {
        case .succeeded:
            _ = complete(paymentId: record.paymentId, paymentHash: op.invoiceHash, success: true)
            applyFee(op, app: app, wallet: wallet, feePaidSats: reportedPaidFeeSats(op.invoiceHash) ?? row?.feePaidSats)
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

    /// Whether the invoice's record is still held as the list shows it pending, or can't be read.
    private func isOpen(_ invoiceHash: String, in rows: [QuickPayReconcileRow]?) -> Bool {
        guard let record = store.record(matching: invoiceHash) else { return false }
        let row = settlingRow(of: record, in: rows)
        return row?.status == .pending || (row == nil && rows == nil)
    }

    private func paymentRows(of invoiceHash: String) async -> [QuickPayReconcileRow]? {
        await list([invoiceHash]).rows(of: invoiceHash)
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
