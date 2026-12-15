import Foundation
import Paykit

/// The wallet calls Allowances need (Paykit host guide, "Allowances").
protocol PaykitAllowancesWallet: Sendable {
    func allowances() async throws -> [AllowanceView]
    func proposeExecutableAllowance(to: Data, terms: AllowanceTerms, userConfirmed: Bool) async throws -> SentAllowance
    func acceptExecutableAllowance(record: Data, userConfirmed: Bool) async throws -> String
    func acceptAllowance(record: Data) async throws -> String
    func rejectAllowance(record: Data) async throws -> String
    func endAllowance(record: Data) async throws -> String
    func confirmAllowanceExecutor(hold: AllowanceHold, userConfirmed: Bool) async throws
    func resumeAllowanceExecutor(record: Data) async throws
    func reconcileAllowance(record: Data) async throws -> AllowanceUsage?
    func ledgerAlarm() async throws -> DispatchAlarm?
    /// Reads the feed once, so a `record_read_owed` edit can go again.
    func catchUp() async throws
}

extension NativeWallet: PaykitAllowancesWallet {}

/// An Allowance as the screens show it. Limits are in sats; the hold stays opaque until the user confirms under it.
struct PaykitAllowance: Identifiable {
    enum Status: Equatable {
        case active
        case awaitingAnswer
        case awaitingMyAnswer
        case declined
        case ended
        case conflicted
    }

    let record: Data
    let counterparty: String
    let role: AllowanceRole?
    let status: Status
    let perPaymentMaxSats: UInt64?
    let monthlyLimitSats: UInt64?
    /// The terms are Bitkit's own (bitcoin, a whole-sat per-payment maximum and one limit per calendar month, nothing
    /// else capped). Others can't be shown truly, so they can't be accepted here.
    let hasBitkitTerms: Bool
    /// The user must confirm this Allowance's executor again before it pays.
    let needsConfirmation: Bool
    let hold: AllowanceHold

    var id: Data {
        record
    }

    /// This identity pays under it.
    var isAllower: Bool {
        role == .allower
    }

    var canEnd: Bool {
        status == .active || status == .awaitingAnswer
    }

    init?(_ view: AllowanceView) {
        guard let counterparty = try? PaykitWalletContacts.publicKey(view.counterparty) else { return nil }
        record = view.record
        self.counterparty = counterparty
        role = view.role
        status = Self.status(view.status, proposedHere: view.proposedHere)
        let limits = view.terms.flatMap(Self.bitkitLimits)
        hasBitkitTerms = limits != nil
        perPaymentMaxSats = limits?.perPayment
        monthlyLimitSats = limits?.monthly
        needsConfirmation = view.confirmationNeeded
        hold = view.hold
    }

    static func bitkitLimits(_ terms: AllowanceTerms) -> (perPayment: UInt64, monthly: UInt64)? {
        guard terms.asset == PaykitBitcoin.asset, terms.lifetimeAmountLimit == nil, terms.periodLimits.count == 1,
              terms.activeFrom == nil, terms.expiresAt == nil, terms.allowedPaymentEndpointIdentifiers == nil,
              terms.perPaymentAmount.flatMap({ PaykitBitcoin.sats($0.minimum) }) == 0,
              let limit = terms.periodLimits.first, limit.paymentCountLimit == nil,
              case let .anchored(every, unit, anchor) = limit.period, every == 1, unit == "month",
              anchor == PaykitWalletAllowances.monthAnchor,
              let monthly = limit.amountLimit.flatMap(PaykitBitcoin.sats),
              let perPayment = terms.perPaymentAmount.flatMap({ PaykitBitcoin.sats($0.maximum) })
        else { return nil }
        return (perPayment, monthly)
    }

    static func status(_ status: AllowanceStatus, proposedHere: Bool) -> Status {
        switch status {
        case .proposed: proposedHere ? .awaitingAnswer : .awaitingMyAnswer
        case .accepted: .active
        case .rejected: .declined
        case .ended: .ended
        case .conflicted, .awaitingConflictCheck, .other: .conflicted
        }
    }
}

enum PaykitAllowanceError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        t("subscriptions__allowance_error_unavailable")
    }
}

/// Allowances on the open Paykit wallet. Automatic payment under them is held: the payment method can't give the
/// account-wide history `allowanceHistory` asks for, so usage stays unknown and nothing pays by itself.
final class PaykitWalletAllowances: @unchecked Sendable {
    static let shared = PaykitWalletAllowances()

    /// Posted when an Allowance changed, or the wallet closed, so screens that show them reload. Only a change also marks
    /// the wallet backup.
    static let changedNotification = Notification.Name("PaykitAllowancesChanged")

    /// Bitkit's terms: a per-payment range up to a maximum and a limit per anchored UTC calendar month.
    static let monthAnchor = "2025-01-01T00:00:00Z"

    private static let context = "PaykitWalletAllowances"

    private let wallet: @Sendable () async -> PaykitAllowancesWallet?
    private let lock = NSLock()
    /// Executors that answered `AllowanceNotResumed`: no wait clears that, so they aren't retried.
    private var notResumed: Set<Data> = []
    private var shownAlarm: DispatchAlarm?

    init(wallet: @escaping @Sendable () async -> PaykitAllowancesWallet? = { await PaykitWalletService.shared.nativeWallet }) {
        self.wallet = wallet
    }

    func allowances() async throws -> [PaykitAllowance] {
        try await openWallet().allowances().compactMap(PaykitAllowance.init)
    }

    /// The user confirmed the counterparty, the limits and that this wallet pays under them.
    func propose(to publicKey: String, perPaymentSats: UInt64, monthlySats: UInt64) async throws {
        let peer = try PaykitWalletContacts.peer(publicKey)
        let wallet = try await openWallet()
        _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
            try await wallet.proposeExecutableAllowance(
                to: peer, terms: Self.terms(perPaymentSats: perPaymentSats, monthlySats: monthlySats), userConfirmed: true
            )
        }
        notifyChanged()
    }

    /// Accepting as the payer grants this wallet's executor, on the user's yes.
    func accept(_ allowance: PaykitAllowance) async throws {
        let wallet = try await openWallet()
        _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
            if allowance.isAllower {
                try await wallet.acceptExecutableAllowance(record: allowance.record, userConfirmed: true)
            } else {
                try await wallet.acceptAllowance(record: allowance.record)
            }
        }
        notifyChanged()
    }

    func reject(_ allowance: PaykitAllowance) async throws {
        let wallet = try await openWallet()
        _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
            try await wallet.rejectAllowance(record: allowance.record)
        }
        notifyChanged()
    }

    func end(_ allowance: PaykitAllowance) async throws {
        let wallet = try await openWallet()
        _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
            try await wallet.endAllowance(record: allowance.record)
        }
        notifyChanged()
    }

    /// Called only after the screen showed the counterparty, the terms and this executor, on the user's yes.
    func confirmExecutor(_ allowance: PaykitAllowance) async throws {
        let wallet = try await openWallet()
        try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
            try await wallet.confirmAllowanceExecutor(hold: allowance.hold, userConfirmed: true)
        }
        // A confirmed executor may resume again.
        _ = lock.withLock { notResumed.remove(allowance.record) }
        notifyChanged()
    }

    /// A sign-out or wipe ends this identity's Allowances on the device: what was held for them goes, and screens reload.
    func reset() {
        lock.withLock {
            notResumed.removeAll()
            shownAlarm = nil
        }
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }

    /// Verified usage, or nil when it is unknown, as it is while the payment history is incomplete.
    func usage(_ allowance: PaykitAllowance) async -> AllowanceUsage? {
        do {
            return try await openWallet().reconcileAllowance(record: allowance.record)
        } catch {
            Logger.warn("Allowance usage not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return nil
        }
    }

    // MARK: Feed

    /// After each `receive`: resumes the executor of each accepted Allowance this wallet pays under, until it answers.
    /// One that answers `AllowanceNotResumed` stops; any other failure goes again after the next `receive`.
    func afterReceive(_ wallet: PaykitAllowancesWallet) async {
        let allowances: [AllowanceView]
        do {
            allowances = try await wallet.allowances()
        } catch {
            Logger.warn("Allowances not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return
        }
        var resumed = false
        for allowance in allowances where Self.needsResume(allowance) && !lock.withLock({ notResumed.contains(allowance.record) }) {
            // A feed that teardown cancelled resumes nothing more on the closing wallet.
            guard !Task.isCancelled else { return }
            do {
                try await wallet.resumeAllowanceExecutor(record: allowance.record)
                resumed = true
            } catch {
                if Self.isNotResumed(error) {
                    lock.withLock { _ = notResumed.insert(allowance.record) }
                }
                Logger.warn("Allowance executor not resumed: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        guard !Task.isCancelled, resumed else { return }
        notifyChanged()
    }

    /// A ledger alarm stops every new payment, manual ones too, so the user hears of it when the wallet opens or after the
    /// read that raised it, once per alarm, and is sent to their signer (host guide, "Allowances").
    @discardableResult
    func showLedgerAlarm(
        _ wallet: PaykitAllowancesWallet,
        show: @Sendable () async -> Void = { await PaykitWalletAllowances.showLedgerAlarmToast() }
    ) async -> Bool {
        do {
            let alarm = try await wallet.ledgerAlarm()
            guard !Task.isCancelled else { return false }
            let isNew = lock.withLock {
                defer { shownAlarm = alarm }
                return alarm != nil && alarm != shownAlarm
            }
            guard isNew, let alarm else { return false }
            Logger.error("Paykit ledger alarm: \(alarm)", context: Self.context)
            await show()
            return true
        } catch {
            Logger.warn("Paykit ledger alarm not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return false
        }
    }

    static func showLedgerAlarmToast() async {
        guard !ToastWindowManager.areToastsDisabled() else { return }
        await MainActor.run {
            ToastWindowManager.shared.showToast(Toast(
                type: .error,
                title: t("paykit__ledger_alarm_title"),
                description: t("paykit__ledger_alarm_description"),
                accessibilityIdentifier: "PaykitLedgerAlarmToast"
            ))
        }
    }

    /// Until consent is held: a freshly accepted executable Allowance stays unconsented until the resume lands its first
    /// grant, which the host retries until it succeeds (Paykit host guide, "Allowances"). One that needs confirming waits
    /// for the user.
    static func needsResume(_ allowance: AllowanceView) -> Bool {
        allowance.status == .accepted && allowance.role == .allower && !allowance.consented && !allowance.confirmationNeeded
    }

    static func isNotResumed(_ error: Error) -> Bool {
        switch error as? WalletError {
        case let .NeedsUser(failure), let .Permanent(failure), let .RetryLater(failure), let .NotSent(failure):
            ["allowance_not_resumed", "allowance_not_resumed_after_restore"].contains(failure.code())
        default:
            false
        }
    }

    static func terms(perPaymentSats: UInt64, monthlySats: UInt64) -> AllowanceTerms {
        AllowanceTerms(
            asset: PaykitBitcoin.asset,
            perPaymentAmount: PerPaymentRange(minimum: PaykitBitcoin.amount(sats: 0), maximum: PaykitBitcoin.amount(sats: perPaymentSats)),
            periodLimits: [
                PeriodLimit(
                    amountLimit: PaykitBitcoin.amount(sats: monthlySats),
                    paymentCountLimit: nil,
                    period: .anchored(every: 1, unit: "month", anchor: monthAnchor)
                ),
            ],
            lifetimeAmountLimit: nil,
            activeFrom: nil,
            expiresAt: nil,
            allowedPaymentEndpointIdentifiers: nil
        )
    }

    private func openWallet() async throws -> PaykitAllowancesWallet {
        guard let wallet = await wallet() else { throw PaykitRequestsError.walletUnavailable }
        return wallet
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
        PaykitWalletService.markBackupChanged()
    }
}
