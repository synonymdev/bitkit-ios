import BitkitCore
import Combine
import Foundation
import LDKNode
import os
import Paykit

/// What a payment outcome does in the app: a paid one puts the payee on the payment's activity, one that may already
/// have paid is kept as a check the request list and the activity show, and the user hears how a payment ended.
/// Registered at launch, before any `receive` can hand Paykit's outcomes to the host.
struct PaykitAppOutcomeEffects: PaykitOutcomeEffects {
    enum Notice: Equatable {
        case paid
        /// A payment without a request went through.
        case contactPaid
        case paidAutomatically(counterparty: String, sats: UInt64)
        case failed
        /// A payment without a request failed. It names no reason, which would read as if it were about the payment on the screen.
        case contactPaymentFailed
        /// Failed for a reason the user is told.
        case refused(PaykitPaymentRefusal)
        case needsCheck
    }

    /// Where a paid attempt shows: a wallet activity, by payment hash or txid, or a USDT transfer.
    enum Activity: Equatable {
        /// A Lightning payment, by payment hash, or an on-chain send, by txid.
        case wallet(id: String)
        case usdt(transferId: String)
    }

    /// Nobody was told of an automatic payment.
    private struct Untold: Error {}

    private static let context = "PaykitAppOutcomeEffects"

    let checks: PaykitPaymentChecks
    let linkContact: @Sendable (_ publicKey: String, _ activity: Activity) async throws -> Void
    /// Returns whether the user was told.
    let notify: @MainActor @Sendable (Notice) async -> Bool
    /// Shows a paid attempt that a hardware wallet signed in that wallet's activity, with its payee and tags: only its
    /// watcher would show it otherwise, later and without them.
    var recordSigned: @Sendable (_ attempt: PaykitMethodAttempt, _ publicKey: String?) async -> Void = { _, _ in }
    /// What the rail kept of an on-chain attempt's send.
    var onchainSend: @Sendable (_ attemptId: String) -> PaykitRailOnchainSend? = { PaykitRailOnchainSends.shared.send($0) }
    /// Whether the app itself tells how an attempt it follows ended, so a notice would tell it twice.
    var isToldByApp: @Sendable (_ attemptId: String, _ isPaid: Bool) async -> Bool = { attemptId, isPaid in
        await AppViewModel.followingPayments?.tellsEnd(ofAttempt: attemptId, isPaid: isPaid) ?? false
    }

    /// Saves that the user was told that an automatic payment was paid.
    var noteToldPaid: @Sendable (_ attemptId: String) throws -> Void = { try PaykitMethodJournal.live.noteToldPaid($0) }
    /// Adds a payment to the wallet's activity, unless it has one with its ID.
    var addMissing: @Sendable (LightningActivity) async throws -> Void = { _ in }
    let toldPayments = PaykitToldPayments()

    /// Whether the app itself knows an attempt it follows as paid. Only looks.
    var isPaidInApp: @Sendable (_ attemptId: String) async -> Bool = { attemptId in
        await AppViewModel.followingPayments?.isPaid(attempt: attemptId) ?? false
    }

    static let live = PaykitAppOutcomeEffects(
        checks: .live,
        linkContact: { publicKey, activity in
            switch activity {
            case let .wallet(id):
                try await linkWalletActivity(
                    publicKey: publicKey, id: id, contacts: ActivityService.sentPaymentContacts,
                    setContact: { publicKey, id in
                        // A Lightning payment reaches the activity list only once LDK's payments are synced into it. Without a
                        // running node its list waits for the start, and a payment Spark made is listed without it.
                        if LightningService.shared.isRunning, let payments = await LightningService.shared.listPayments() {
                            try await CoreService.shared.activity.syncLdkNodePayments(payments)
                        }
                        try await CoreService.shared.activity.setContact(publicKey, forActivity: id, onlyIfNone: true)
                    }
                )
            case let .usdt(transferId):
                try PaykitUsdtContacts.live.set(publicKey, forTransfer: transferId)
            }
        },
        notify: { await deliver($0) },
        recordSigned: { attempt, publicKey in
            guard let signed = attempt.signedTransaction,
                  let sats = PaykitBitcoin.satsRoundedUp(Amount(asset: PaykitBitcoin.asset, value: attempt.amountValue))
            else { return }
            await HwSendSignView.recordPaymentResult(
                HwFundingBroadcastResult(
                    txId: signed.txid, miningFeeSats: signed.feeSats, feeRate: UInt64(attempt.satsPerVbyte ?? 0),
                    totalSpent: sats.saturatingAdd(signed.feeSats)
                ),
                walletId: signed.walletId, address: attempt.payload, amount: sats, contactPublicKey: publicKey, tags: attempt.tags ?? []
            )
        },
        addMissing: { try await CoreService.shared.activity.insertMissing([.lightning($0)]) }
    )

    /// Puts the payee on a wallet activity. The contact is remembered first, so a row written while it is set still takes
    /// it, and forgotten once set; kept when setting it fails, for the row written later.
    static func linkWalletActivity(
        publicKey: String,
        id: String,
        contacts: SentPaymentContacts,
        setContact: (_ publicKey: String, _ id: String) async throws -> Void
    ) async throws {
        contacts.remember(publicKey, forPayment: id)
        try await setContact(publicKey, id)
        contacts.forget(payment: id)
    }

    /// What the user is told about `outcome`; nil while it can still change on its own, for an automatic payment that failed,
    /// whose request opens for the user instead, and for one a restore brought back, whose request says that it may be paid.
    static func notice(for outcome: PaymentOutcome, payment: PaymentEntry? = nil, attempt: PaykitMethodAttempt?) -> Notice? {
        switch PaykitOutcomeRank(outcome) {
        case .paid: paidNotice(payment: payment, attempt: attempt)
        case .failed where payment?.allowance != nil: nil
        case .failed where attempt?.allowance != nil: nil
        case .failed where attempt.map { $0.paysFor == nil } == true: .contactPaymentFailed
        case .failed: attempt?.refusal.map { .refused($0) } ?? .failed
        case .needsCheck where payment?.restored == true && payment?.requestHash != nil: nil
        case .needsCheck: .needsCheck
        case .open: nil
        }
    }

    func apply(
        _ outcome: PaymentOutcome, payment: PaymentEntry?, attempt: PaykitMethodAttempt?, isShown: Bool,
        removals: Int = ToastWindowManager.paymentToastRemovals
    ) async throws {
        let attemptId = PaykitOutcomeRank.attemptId(outcome)
        switch PaykitOutcomeRank(outcome) {
        case .paid:
            try checks.clear(attemptId: attemptId)
            await link(payment: payment, attempt: attempt)
        case .failed:
            try checks.clear(attemptId: attemptId)
        case .needsCheck:
            // Saved before the outcome is acknowledged, so the user sees it until a conclusive outcome replaces it.
            try checks.save(PaykitPaymentCheck(
                attemptId: attemptId,
                requestHash: payment?.requestHash,
                periodStart: payment?.period?.startsAt,
                activity: attempt.flatMap(activity(of:))
            ))
        case .open:
            break
        }
        guard !isShown, let notice = Self.notice(for: outcome, payment: payment, attempt: attempt) else { return }
        // Paykit can still doubt a payment that the app saw settle, as while its service is away. Then only the check stays.
        let isKnown = if notice == .needsCheck {
            await isPaidInApp(attemptId)
        } else {
            await isToldByApp(attemptId, PaykitOutcomeRank(outcome) == .paid)
        }
        guard !isKnown else { return }
        guard PaykitOutcomeRank(outcome) == .paid else {
            await tell(notice, removals: removals)
            return
        }
        guard attempt?.isToldPaid != true else { return }
        // By its ID, as the journal can fail to give the attempt.
        guard await toldPayments.once(attemptId, { await tell(notice, removals: removals) }).value else {
            // Paykit names it again with the next read of the feed, also once its identity is back, as this one isn't handled.
            // By its Allowance, as the notice doesn't tell when the journal can't give the attempt.
            guard payment?.allowance == nil, attempt?.allowance == nil else { throw Untold() }
            return
        }
        saveTold(attempt)
    }

    func tellPaid(_ attempt: PaykitMethodAttempt, to payee: Data, removals: Int) {
        guard let notice = Self.automaticNotice(payee: payee, attempt: attempt), ToastWindowManager.paymentToastRemovals == removals
        else { return }
        toldPayments.once(attempt.attemptId) {
            guard await tell(notice, removals: removals) else { return false }
            saveTold(attempt)
            return true
        }
    }

    /// Saved only once it is told: an app that closes in between tells it again with Paykit's outcome, rather than never.
    private func saveTold(_ attempt: PaykitMethodAttempt?) {
        guard let attempt, attempt.allowance != nil else { return }
        do {
            try noteToldPaid(attempt.attemptId)
        } catch {
            Logger.warn("Not saved that an automatic payment was told: \(error)", context: Self.context)
        }
    }

    /// Whether it was told: the identity that paid can leave until then.
    @MainActor
    @discardableResult
    private func tell(_ notice: Notice, removals: Int) async -> Bool {
        guard ToastWindowManager.paymentToastRemovals == removals else { return false }
        return await notify(notice)
    }

    func keepUnanswered(_ attempt: PaykitMethodAttempt, for id: PaykitIncomingRequest.ID?) throws {
        try checks.save(PaykitPaymentCheck(
            attemptId: attempt.attemptId, requestHash: id?.request.requestHash, periodStart: id?.periodStart, activity: activity(of: attempt)
        ))
    }

    func showOpen(_ attempt: PaykitMethodAttempt) async throws {
        guard let paymentHash = attempt.paymentHash, let bolt11 = attempt.bolt11,
              let sats = PaykitBitcoin.satsRoundedUp(Amount(asset: PaykitBitcoin.asset, value: attempt.amountValue))
        else { return }
        let timestamp = attempt.createdAtMs / 1000
        try await addMissing(LightningActivity(
            walletId: WalletScope.default,
            // What the node calls the payment, so its own record of it lands on the same row.
            id: paymentHash,
            txType: .sent,
            status: .pending,
            value: sats,
            fee: 0,
            invoice: bolt11,
            message: Self.description(ofInvoice: bolt11),
            timestamp: timestamp,
            preimage: nil,
            contact: attempt.payee.flatMap { try? PaykitWalletContacts.publicKey($0) },
            createdAt: timestamp,
            updatedAt: timestamp,
            seenAt: nil
        ))
    }

    /// Only a hash of the description stands in some invoices.
    private static func description(ofInvoice bolt11: String) -> String {
        guard case let .direct(description)? = try? Bolt11Invoice.fromStr(invoiceStr: bolt11).invoiceDescription() else { return "" }
        return description
    }

    /// By what Paykit has of the payment where the journal can't give the attempt.
    private static func paidNotice(payment: PaymentEntry?, attempt: PaykitMethodAttempt?) -> Notice {
        let isForNoRequest = attempt.map { $0.paysFor == nil } ?? payment.map { $0.requestHash == nil } ?? false
        let paid = isForNoRequest ? Notice.contactPaid : .paid
        guard let payment else { return paid }
        let notice: Notice? = if let attempt {
            automaticNotice(payee: payment.payee, attempt: attempt)
        } else if payment.allowance != nil {
            automaticNotice(payee: payment.payee, sats: PaykitBitcoin.satsRoundedUp(payment.paid ?? payment.amount))
        } else {
            nil
        }
        return notice ?? paid
    }

    private static func automaticNotice(payee: Data, attempt: PaykitMethodAttempt) -> Notice? {
        attempt.allowance == nil ? nil : automaticNotice(payee: payee, sats: attempt.sats)
    }

    private static func automaticNotice(payee: Data, sats: UInt64?) -> Notice? {
        guard let sats, let counterparty = try? PaykitWalletContacts.publicKey(payee) else { return nil }
        return .paidAutomatically(counterparty: counterparty, sats: sats)
    }

    /// The activity an attempt made, once its rail gave one.
    static func activity(_ attempt: PaykitMethodAttempt) -> Activity? {
        switch attempt.rail {
        case .lightning: attempt.paymentHash.map { .wallet(id: $0) }
        case .onchain: attempt.txid.map { .wallet(id: $0) }
        case .usdt: attempt.usdtQuoteId.map { .usdt(transferId: $0) }
        }
    }

    /// The activity row an attempt shows as. A swap pays on-chain through a Lightning hold payment, the row the wallet's
    /// activity lists for it, while its claim txid has none. A transaction whose broadcast went unanswered can be listed too,
    /// though the attempt has no txid before that settles.
    func activity(of attempt: PaykitMethodAttempt) -> Activity? {
        guard attempt.rail == .onchain, let send = onchainSend(attempt.attemptId) else { return Self.activity(attempt) }
        return (send.holdHash ?? attempt.txid ?? send.candidateTxid).map { .wallet(id: $0) }
    }

    private func link(payment: PaymentEntry?, attempt: PaykitMethodAttempt?) async {
        await link(attempt, to: payment.flatMap { try? PaykitWalletContacts.publicKey($0.payee) })
    }

    /// Puts the payee `publicKey` on the activity that `attempt` paid with.
    func link(_ attempt: PaykitMethodAttempt?, to publicKey: String?) async {
        if let attempt, attempt.signedTransaction != nil {
            return await recordSigned(attempt, publicKey)
        }
        guard let publicKey, let attempt, let activity = activity(of: attempt) else { return }
        // A missing activity must not hold back the outcome: it is acknowledged either way, and the link is only lost.
        do {
            try await linkContact(publicKey, activity)
        } catch {
            Logger.warn("Paykit payment not linked to its contact: \(error)", context: Self.context)
        }
    }

    /// Shows `notice` and returns whether the user was told. That of an automatic payment gets to iOS or a toast only later, and can be
    /// dropped until then.
    @MainActor
    private static func deliver(_ notice: Notice) async -> Bool {
        guard case .paidAutomatically = notice, !ToastWindowManager.areToastsDisabled() else {
            show(notice)
            return true
        }
        return await withCheckedContinuation { show(notice, delivery: PaykitNoticeDelivery($0)) }
    }

    /// Nothing else tells such an end, so a message about another payment waits until this one was there to read.
    @MainActor
    static func show(_ notice: Notice, delivery: PaykitNoticeDelivery? = nil) {
        guard !ToastWindowManager.areToastsDisabled() else { return }
        switch notice {
        case .paid, .contactPaid:
            Haptics.notify(.success)
            ToastWindowManager.shared.showToast(Toast(
                type: .success,
                title: t(notice == .paid ? "wallet__payment_request" : "wallet__toast_payment_success_title"),
                description: t("wallet__payment_request_paid"),
                accessibilityIdentifier: "PaymentRequestPaidToast",
                interruptible: false
            ))
        case let .paidAutomatically(counterparty, sats):
            PaykitWalletAllowances.tell(.paidAutomatically(counterparty: counterparty, sats: sats, delivery: delivery))
        case .failed:
            showFailure(t("wallet__payment_request_failed"))
        case .contactPaymentFailed:
            showFailure(t("wallet__payment_request_failed"), title: t("slashtags__error_pay_title"))
        case let .refused(refusal):
            showFailure(t(refusal.messageKey))
        case .needsCheck:
            Haptics.notify(.warning)
            ToastWindowManager.shared.showToast(Toast(
                type: .warning,
                title: t("wallet__payment_request"),
                description: t("wallet__payment_request_needs_check"),
                accessibilityIdentifier: "PaymentRequestNeedsCheckToast",
                interruptible: false
            ))
        }
    }

    @MainActor
    private static func showFailure(_ description: String, title: String = t("wallet__payment_request")) {
        Haptics.notify(.error)
        ToastWindowManager.shared.showToast(Toast(
            type: .error,
            title: title,
            description: description,
            accessibilityIdentifier: "PaymentRequestFailedToast",
            interruptible: false
        ))
    }
}

/// The payments told as paid since the app started, so that each is told once also while the journal can't be written or read.
final class PaykitToldPayments: Sendable {
    private let tellings = OSAllocatedUnfairLock(initialState: [String: (id: UUID, task: Task<Bool, Never>)]())

    /// Runs `tell` for the first who asks. All get whether it told; one that didn't leaves it to who asks next.
    @discardableResult
    func once(_ attemptId: String, _ tell: @escaping @Sendable () async -> Bool) -> Task<Bool, Never> {
        tellings.withLock { tellings in
            if let telling = tellings[attemptId] {
                return telling.task
            }
            let id = UUID()
            let task = Task {
                let isTold = await tell()
                if !isTold {
                    self.tellings.withLock { tellings in
                        if tellings[attemptId]?.id == id {
                            tellings[attemptId] = nil
                        }
                    }
                }
                return isTold
            }
            tellings[attemptId] = (id, task)
            return task
        }
    }

    /// Returns once those under way are told and saved.
    func settled() async {
        for telling in tellings.withLock({ Array($0.values) }) {
            _ = await telling.task.value
        }
    }

    func forget() {
        tellings.withLock { $0 = [:] }
    }
}

/// A payment that may have paid, as Paykit reported it or gave no answer for it, or that paid with its record still
/// awaiting confirmation (Paykit spec 7.2, 8.3), until a paid or failed outcome for the same attempt replaces it. Also one that paid,
/// without an activity, where another store can list its request as open.
struct PaykitPaymentCheck: Codable, Equatable {
    let attemptId: String
    let requestHash: Data?
    /// The start in milliseconds of the Billing Period paid, for a subscription.
    let periodStart: UInt64?
    let activityId: String?
    let usdtTransferId: String?

    init(attemptId: String, requestHash: Data?, periodStart: UInt64? = nil, activity: PaykitAppOutcomeEffects.Activity?) {
        self.attemptId = attemptId
        self.requestHash = requestHash
        self.periodStart = periodStart
        switch activity {
        case let .wallet(id):
            activityId = id
            usdtTransferId = nil
        case let .usdt(transferId):
            activityId = nil
            usdtTransferId = transferId
        case nil:
            activityId = nil
            usdtTransferId = nil
        }
    }

    func isFor(_ request: PaykitIncomingRequest) -> Bool {
        requestHash == request.requestId.requestHash && periodStart == request.id.periodStart
    }
}

/// The payments to check, in a file next to the Paykit store so it goes with the store.
struct PaykitPaymentChecks: Sendable {
    let url: URL
    /// The attempts that the payment method knows to have paid nothing.
    var failedAttempts: @Sendable () throws -> Set<String> = { [] }

    static var live: PaykitPaymentChecks {
        PaykitPaymentChecks(url: Env.paykitStorage.appendingPathComponent("payment-checks.json"), failedAttempts: {
            try Set(PaykitMethodJournal.live.attempts().filter { $0.state == .failed }.map(\.attemptId))
        })
    }

    func all() -> [PaykitPaymentCheck] {
        (try? open()) ?? []
    }

    /// Those that still count. Paykit never tells the end of an attempt that only an app before this one knew, but the payment method
    /// can. While that can't be read, each one counts.
    func open() throws -> [PaykitPaymentCheck] {
        let checks = try stored()
        guard !checks.isEmpty, let failed = try? failedAttempts() else { return checks }
        return checks.filter { !failed.contains($0.attemptId) }
    }

    /// The saved checks; none when no file was written yet. A file that can't be read throws, so a write never replaces
    /// the checks it holds.
    func stored() throws -> [PaykitPaymentCheck] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([PaykitPaymentCheck].self, from: Data(contentsOf: url))
    }

    func check(requestHash: Data) -> PaykitPaymentCheck? {
        all().first { $0.requestHash == requestHash }
    }

    func check(activityId: String) -> PaykitPaymentCheck? {
        all().first { $0.activityId?.caseInsensitiveCompare(activityId) == .orderedSame || $0.usdtTransferId == activityId }
    }

    func save(_ check: PaykitPaymentCheck) throws {
        try write(stored().filter { $0.attemptId != check.attemptId } + [check])
    }

    func clear(attemptId: String) throws {
        let checks = try stored()
        guard checks.contains(where: { $0.attemptId == attemptId }) else { return }
        try write(checks.filter { $0.attemptId != attemptId })
    }

    private func write(_ checks: [PaykitPaymentCheck]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(checks).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// The contact each USDT transfer paid through Paykit went to or came from, by transfer ID; USDT transfers carry no contact.
/// Kept by the identity that paid or was paid, its public key in lowercase hex, as another one signed in to this wallet has
/// its own contacts.
struct PaykitUsdtContacts: @unchecked Sendable {
    let defaults: UserDefaults
    var identity: () throws -> Data? = PaykitBackedUpRecords.enrolledIdentity
    static let key = "paykitUsdtContacts"
    /// Held from the read to the write, as payments, a restore and an import can save at the same time.
    private static let lock = NSLock()
    /// Sent after a save that changed something, from the thread that saved: rows name their contact from here.
    static let changed = PassthroughSubject<Void, Never>()

    static var live: PaykitUsdtContacts {
        PaykitUsdtContacts(defaults: .standard)
    }

    /// Nil too for a transfer of another identity than `publicKey`, and while there is none.
    func contact(forTransfer transferId: String, of publicKey: String?) -> String? {
        contacts(of: publicKey)?[transferId]
    }

    func transfers(_ transfers: [UsdtTransfer], with contact: String, of publicKey: String?) -> [UsdtTransfer] {
        guard !transfers.isEmpty, let saved = contacts(of: publicKey) else { return [] }
        return transfers.filter { PubkyPublicKeyFormat.matches(saved[$0.id], contact) }
    }

    private func contacts(of publicKey: String?) -> [String: String]? {
        guard let publicKey, let identity = try? PaykitWalletContacts.peer(publicKey) else { return nil }
        return all()[identity.hex]
    }

    /// The contact's name, or its shortened key, while Paykit's UI is on, for a transfer of the identity `publicKey`.
    static func displayName(forTransfer transferId: String, of publicKey: String?, in contacts: [PubkyContact]) -> String? {
        guard PaykitFeatureFlags.isUIEnabled, let key = live.contact(forTransfer: transferId, of: publicKey) else { return nil }
        return contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, key) }?.displayName ?? PubkyPublicKeyFormat.displayTruncated(key)
    }

    /// Keeps `publicKey` for a transfer of the identity enrolled here. Throws without one, as nothing says then whose transfer
    /// it is, and when that is not `owner`, who can have left this phone while the transfer was looked up.
    func set(_ publicKey: String, forTransfer transferId: String, of owner: Data? = nil) throws {
        guard let identity = try identity(), owner == nil || owner == identity else { throw PaykitContactsError.walletUnavailable }
        guard update({ $0[identity.hex, default: [:]][transferId] = publicKey }) else { return }
        PaykitWalletBackupStore.recordsChanged()
    }

    /// Every identity's contacts, for the wallet backup.
    func all() -> [String: [String: String]] {
        defaults.dictionary(forKey: Self.key) as? [String: [String: String]] ?? [:]
    }

    /// Adds a backup's contacts and keeps the one a transfer already has here.
    func restore(_ contacts: [String: [String: String]]) {
        update { $0.merge(contacts.filter { !$0.value.isEmpty }) { $0.merging($1) { here, _ in here } } }
    }

    /// Returns whether `change` changed anything, which alone is saved.
    @discardableResult
    private func update(_ change: (inout [String: [String: String]]) -> Void) -> Bool {
        let isChanged = Self.lock.withLock {
            let saved = all()
            var contacts = saved
            change(&contacts)
            guard contacts != saved else { return false }
            defaults.set(contacts, forKey: Self.key)
            return true
        }
        if isChanged {
            Self.changed.send()
        }
        return isChanged
    }
}
