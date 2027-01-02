import Combine
import Foundation
import Paykit
import UIKit
import UserNotifications

/// The wallet calls paying under an Allowance reads.
protocol PaykitAutomaticPaymentsWallet: PaykitRequestReading, PaykitAllowListReading {
    func allowances() async throws -> AllowanceList
    func keptPeer(peer: Data) async throws -> KeptPeer
    /// Whether a message of the contact with this identity waits to be judged, as while its sender is looked up.
    func hasUnjudgedMessageFrom(counterparty: Data) async throws -> Bool
    func appId() async throws -> Data
    func reconcileAllowance(record: Data) async throws -> AllowanceUsage?
}

extension NativeWallet: PaykitAutomaticPaymentsWallet {}

/// Where the user opens a request to pay it.
protocol PaykitRequestSheets: AnyObject {
    /// The request whose payment sheet is open, also while the ways to pay it are still looked up.
    @MainActor var openRequest: RequestId? { get }
}

/// What this device keeps about paying under Allowances, beside the payment journal.
struct PaykitAutomaticPaymentState: PaykitStoredState {
    /// Since when this wallet pays under each Allowance, by record in hex, in Unix milliseconds: only what was asked for since
    /// then is paid.
    var startedAtMs: [String: UInt64] = [:]
    /// Those that were accepted but paid nothing at the last read, as while they are paused or what their contact sent isn't all read
    /// and judged: each starts anew once it pays again.
    var stoppedAllowances: Set<String> = []
    /// When Allowances were last switched on, in Unix milliseconds: none pays for what was asked for before.
    var enabledAtMs: UInt64 = 0
    /// When a contact was last known to be deleted or blocked, by their identity in hex, in Unix milliseconds: each Allowance with
    /// them that began by then starts anew, also one Paykit can't read until later. Nil in a file from before this was kept.
    var goneAtMs: [String: UInt64]?
    /// Requests that are the user's to pay for good, by `RequestId.key`: there before the Allowance started, above its limits,
    /// once paid by hand, or with an automatic payment that failed or found the contact's payment details changed.
    var manualRequests: Set<String> = []
    /// The Allowances the user ended here, by record in hex, until Paykit lists them as over. Nil in a file from before this was kept.
    var endingAllowances: Set<String>?
    /// Whether the last look before a read of the feed missed something, so a new Allowance starts as if it had stopped, see
    /// `beginRead`. Nil when none did, and in a file from before this was kept.
    var hasMissedLook: Bool?
    /// The open requests that were there before a read of the feed, or as another Allowance with their contact started, by
    /// `RequestId.key`, each with the Allowances that covered it by then, by record in hex: only these pay it. Nil in a file from
    /// before this was kept.
    var coveredBefore: [String: Set<String>]?
    /// The still-open covered requests whose confirmed insufficient-balance notice was already posted, by `RequestId.key`.
    /// Nil in a file from before this was kept.
    var insufficientBalanceNotified: Set<String>?
}

extension PaykitStateFile where State == PaykitAutomaticPaymentState {
    static var live: Self {
        Self(url: Env.paykitStorage.appendingPathComponent("automatic-payments.json"))
    }
}

/// Pays, without the user, the one-time requests an Allowance this wallet pays under covers, as 3.2 did: in whole sats, from
/// the spending balance and within the Allowance's limits. Anything else stays the user's to pay, subscriptions included.
final class PaykitAutomaticPayments: @unchecked Sendable {
    /// Pays `request` under the Allowance `record` if `isDue` still holds right before; nil, paying nothing, when it
    /// doesn't or while the user pays it.
    typealias Pay = @Sendable (
        _ request: OneTimeRequest, _ record: Data, _ sats: UInt64, _ isDue: @escaping @Sendable () async -> Bool
    ) async throws -> PaykitPayResult?

    /// The covered requests that nothing has paid yet.
    struct Covered: Equatable {
        /// Left out of the user's lists while they are being paid or, for `hiddenWait`, wait for a read of the feed.
        var hidden: Set<RequestId> = []
        /// Shown, but not opening on their own, as they may still be paid.
        var waiting: Set<RequestId> = []
    }

    static let shared = PaykitAutomaticPayments(
        canPayWithFee: { @MainActor in PaykitAutomaticPayments.canPayWithFeeNow($0) },
        areSpendingRailsSettled: { @MainActor in await PaykitAutomaticPayments.spendingSettledNow() },
        isBalanceConfirmedShort: { @MainActor in await PaykitAutomaticPayments.isBalanceConfirmedShortNow($0) },
        isNodeRunning: { @MainActor in LightningService.shared.status?.isRunning == true },
        paymentChecks: { try PaykitPaymentChecks.live.open() },
        insufficientBalanceNotifier: .live,
        walletBusy: {
            PaykitWalletRequests.shared.needsWalletForPayment || PaykitScreenReads.shared.isReading || PaykitWalletService.isFlushing
        },
        allowanceChecked: { PaykitStoreBackups.shared.changed() }
    )

    /// Whose sign-in the app shows.
    @MainActor weak static var profile: PubkyProfileManager?

    @MainActor static var isSignedIn: Bool {
        profile?.automaticPaykitSession != nil
    }

    static let handBacks = PassthroughSubject<Void, Never>()

    /// A request became the user's to pay, so it may open now. One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let handBackPublisher: AnyPublisher<Void, Never> = handBacks.receive(on: DispatchQueue.main).eraseToAnyPublisher()

    private static let context = "PaykitAutomaticPayments"

    /// Refusals a later read can lift: the contact's private list, a record or its key hasn't arrived yet, Paykit waits for one, or
    /// an identity or the server can't be reached or read just now, as in an outage. Also while the server lost the account, doesn't
    /// take this app or contradicts what it showed before, and until all records are listed after it started again. What was asked for
    /// before the loss Paykit never pays by itself then. With each, nothing was paid.
    static let waitingCodes: Set<String> = [
        "waiting_for_list", "record_read_owed", "read_again", "client_not_now", "value_awaits_key", "records_unlisted", "records_not_listed",
        "floor_unreadable", "stopped", "alarm", "chain", "recovery_required", "own_recovery_required", "dispatch_recovery_required",
        "dispatch_not_found", "dispatch_stale_generation", "identity_unavailable", "dispatch_unavailable", "dispatch_not_current",
        "gone", "transport", "homeserver", "scope_keys_awaited",
        // Refused or thrown, it came before the payment began. One that may have gone out is `unknown` instead.
        "transport_no_answer",
        nodeOffCode,
    ]
    /// How long a request that waits for that stays out of the user's lists.
    static let hiddenWait: TimeInterval = 60
    /// How far ahead a contact's clock may be, as Paykit allows for when it tells what they made before a block.
    private static let clockToleranceMs: UInt64 = 5 * 60 * 1000

    private struct InsufficientFailure {
        let request: RequestId
        let sats: UInt64
        let record: Data
        /// `openings` of the request as its payment was tried.
        let openings: Int
    }

    private struct Candidate: @unchecked Sendable {
        let request: OneTimeRequest
        let sats: UInt64
        /// The Allowances one payment of this size fits under.
        let allowances: [AllowanceView]
        /// Every Allowance this wallet pays under, by record in hex.
        let paying: Set<String>

        /// Those it can be paid under now. One whose total Paykit can't tell may have paid more than anything here shows, so
        /// nothing is paid under it until Paykit can tell again. One without consent yet, as right after its acceptance,
        /// is refused until its first grant lands.
        var usable: [AllowanceView] {
            allowances.filter { $0.totals != nil && $0.consented }
        }
    }

    /// The Allowances this wallet pays under, as Paykit lists them.
    private struct Paying: @unchecked Sendable {
        var allowances: [AllowanceView] = []
        /// Those Paykit holds and can't read for now, as it listed them last, and those of the `unclear`. None counts as ended, and
        /// none is paid under.
        var leftOut: [AllowanceView] = []
        /// Those that were accepted and pay nothing now, by record in hex.
        var stopped: Set<String> = []
        /// Every Allowance Paykit lists, by record in hex.
        var listed: Set<String> = []
        /// The contacts with one among them that this wallet pays under or still may.
        var contacts: Set<Data> = []
        /// Those that pay on this phone, or may once they go on. A proposal pays nothing, and none does while they are off.
        var mayYetPay: [AllowanceView] = []
        /// The contacts of whom the wallet can't tell now whether it keeps them.
        var unclear: Set<Data> = []
        /// The contacts it doesn't keep, each with the records of their Allowances in hex.
        var notKept: [Data: Set<String>] = [:]
        /// Those that were accepted and start once Paykit has checked their acceptance.
        var checked: [AllowanceView] = []
        /// Whether Paykit can read all it holds.
        var isWhole = true
        /// As in `AllowanceList`.
        var hasAllThatOpen = true

        /// Those with these records, in hex, don't start yet, so they count as stopped.
        mutating func hold(_ records: Set<String>) {
            stopped.formUnion(records)
            allowances.removeAll { records.contains($0.record.hex) }
        }
    }

    /// A wake may have read the feed while this process was gone. The marker belongs to the wallet's directory.
    private var wakeCheck: URL {
        PaykitWalletWake.missedAllowanceCheck(in: file.url.deletingLastPathComponent())
    }

    /// The looks for waiting messages, one before each read of the feed.
    private struct Looks {
        var readsUnderWay = 0
        /// How many didn't count since the last one that did: a message judged meanwhile can be a request from before an Allowance.
        var missed = 0
    }

    /// Posts and clears strictly informational notifications when insufficient balance is confirmed.
    struct InsufficientBalanceNotifier: Sendable {
        var isAllowed: @Sendable () async -> Bool
        /// The last closure asks whether the shortfall still stands, right before the notice is added.
        var post: @Sendable (String, String, String?, @escaping @Sendable () -> Bool, @escaping @Sendable () async -> Bool) async -> Bool
        var activeKeys: @Sendable () async -> Set<String>
        var remove: @MainActor @Sendable (_ requestKeys: Set<String>) async -> Void
        var removeAll: @MainActor @Sendable () async -> Void

        static let noop = Self(
            isAllowed: { false },
            post: { _, _, _, _, _ in false },
            activeKeys: { [] },
            remove: { _ in },
            removeAll: {}
        )

        static let live = Self(
            isAllowed: {
                let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                let enabled = await MainActor.run { UserDefaults.standard.bool(forKey: "enableNotifications") }
                return (status == .authorized || status == .provisional) && enabled
            },
            post: { requestKey, subjectText, identity, isCurrent, isStillShort in
                await PaykitAllowanceNotifier.postInsufficientBalance(
                    requestKey: requestKey, subjectText: subjectText, identity: identity, isCurrent: isCurrent, isStillShort: isStillShort
                )
            },
            activeKeys: { await PaykitAllowanceNotifier.activeInsufficientBalanceKeys() },
            remove: { keys in
                guard !keys.isEmpty else { return }
                await PaykitAllowanceNotifier.removeInsufficientBalance(requestKeys: keys).value
            },
            removeAll: {
                await PaykitAllowanceNotifier.removeAllInsufficientBalance().value
            }
        )
    }

    private let wallet: @Sendable () async -> PaykitAutomaticPaymentsWallet?
    private let reads = PaykitWalletReads.shared
    private let file: PaykitStateFile<PaykitAutomaticPaymentState>
    private let journal: PaykitMethodJournal
    private let isEnabled: @Sendable () -> Bool
    private let isAppActive: @Sendable () async -> Bool
    private let isSignedIn: @Sendable () async -> Bool
    private let canPay: @Sendable (UInt64) async -> Bool
    /// Whether the balance covers an amount with its fee limit, for a request a refusal left to the user.
    private let canPayWithFee: @Sendable (UInt64) async -> Bool
    private let areSpendingRailsSettled: @Sendable () async -> Bool
    private let isBalanceConfirmedShort: @Sendable (UInt64) async -> Bool
    /// Without the node Spark pays alone, and that takes a BOLT11 invoice.
    private let isNodeRunning: @Sendable () async -> Bool
    private let paymentChecks: @Sendable () throws -> [PaykitPaymentCheck]
    private let insufficientBalanceNotifier: InsufficientBalanceNotifier
    private let walletBusy: @Sendable () -> Bool
    private let allowanceChecked: @Sendable () -> Void
    private let currentIdentity: @Sendable () -> String?
    private let isStoreLost: @Sendable () -> Bool
    /// While Ring's approval is missing for Bitkit's own pubky, nothing is paid by itself. Not part of `isEnabled`, as switching off
    /// hands requests back.
    private let isOwnKeyHeldBack: @Sendable () -> Bool
    /// Whether they are on the list of contacts the user deleted.
    private let isListedDeleted: @Sendable (_ peer: Data) -> Bool
    /// Whether the last read of the feed got to its end, with what the user's other devices changed.
    private let wasReadToEnd: @Sendable (_ wallet: PaykitAutomaticPaymentsWallet) -> Bool
    private let pay: Pay
    private let tell: @Sendable (PaykitAllowanceEvent) -> Void
    /// Has what waits to be sent to contacts go out, without a wait for it.
    private let sendQueued: @Sendable () -> Void
    /// Has the feed read without waiting for something new.
    private let readFeed: @Sendable () -> Void
    /// Has the lists wait for the payments.
    private let awaited: PaykitAwaitedPayments
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async -> Void
    private let lock = NSLock()
    /// Requests handed to the user, by `RequestId.key`, each with every Allowance this wallet paid under then: once these
    /// change or the app starts again, one that isn't the user's for good is tried once more.
    private var handedBack: [String: Set<String>] = [:]
    /// What became the user's for good since the app started, by `RequestId.key`, also if it couldn't be written down.
    private var leftForGood: Set<String> = []
    /// What the log says already about requests Paykit leaves to the user, as each pass comes to them again.
    private var toldLeft: Set<String> = []
    /// Requests whose confirmed insufficient-balance notice was posted in this process, by `RequestId.key`.
    private var notifiedInsufficientBalance: Set<String> = []
    /// Requests whose Allowance Paykit held, by `RequestId.key`, each with the read of the feed it did so after.
    private var allowanceHeldAt: [String: Int] = [:]
    private var readCount = 0
    /// Allowances whose executor was refused for good, by record: no wait clears that, so nothing is paid under them.
    private var notResumed: Set<Data> = []
    /// The requests the running pass still has to pay, by `RequestId.key`: from its start, so none shows while an earlier one
    /// is paid.
    private var due: Set<String> = []
    /// Requests the last pass put off until the next read, by `RequestId.key`, and since when.
    private var deferred: [String: Date] = [:]
    private var pass: Task<Void, Never>?
    private var isAnotherPassDue = false
    /// Incremented on stop/reset so background insufficient-balance notice tasks drop stale work immediately.
    private var noticeEpoch = 0
    /// Monotonic identifier for scheduled notice tasks so an earlier task never clears a newer one.
    private var noticeGeneration = 0
    /// Serialized background insufficient-balance notice task, kept off the payment and proof-sending path.
    private var noticeTask: Task<Void, Never>?
    private var postedCheckQueued = false
    private var noticeWork: [Int: Task<Void, Never>] = [:]
    private var monthlyChecks: [Data: MonthlyCheck] = [:]

    /// What one missed check for this open wallet waits for.
    private struct DeferredNotices {
        weak var wallet: (any PaykitAutomaticPaymentsWallet & AnyObject)?
        let version: Int
        let identity: String
        let epoch: Int
        var needsChannels = false
        var needsSpark = false
        var needsTransferEnd = false
        var ready: Bool {
            !needsChannels && !needsSpark
        }
    }

    enum NoticeWait { case wallet, channels, spark, transfer, sheet }

    /// Only a fee failure can wait for Spark or the end of a transfer.
    static let deferNotice = TaskLocal<(@Sendable (NoticeWait) -> Void)?>(wrappedValue: nil)
    private static let noticeFailure = TaskLocal<InsufficientFailure?>(wrappedValue: nil)
    private var deferredNotices: DeferredNotices?
    /// Payments that failed for lack of funds and that nothing told of yet, by `RequestId.key`. Each request is the user's by now, so
    /// only these bring its notice. One stays until the notice came, a check finds it covered, or the request is over or was seen.
    private var keptFailures: [String: InsufficientFailure] = [:]
    /// Whether a request is open to pay. A kept refusal is not checked again until it closes.
    private var isRequestOpen = false
    /// How often each request was opened to pay. The user saw it, so a notice check that began before says nothing of it any more.
    private var openings: [String: Int] = [:]
    /// The wallet for which Paykit knows every payment made before it opened, as the feed settled after a restore or a loss of
    /// the service's data. Until then Paykit refuses to pay.
    private weak var reconciled: AnyObject?
    /// How often `reconciled` stopped counting for a loss or a new start of the account.
    private var reconciliationsAwaited = 0
    /// Whether a message waits in the feed that may be the answer to an Allowance.
    private var isAnswerDeferred = false
    /// Whether the last read of the feed left something unsent that Paykit kept, as the removal of a contact.
    private var keepsBatches = false
    /// Since when contacts were gone as the last read of the feed began, for the pass after it. Empty unless that read brought all there
    /// is, as Paykit can still lack an Allowance with one of them before.
    private var goneBeforeRead: [String: UInt64] = [:]
    /// The Allowances that start anew once the feed was read, by record in hex, as they were last looked at, each with the number of
    /// its wait. One that stopped again since it started waits anew.
    private var heldForRead: [String: Int] = [:]
    private var lastWait = 0
    /// Those that were as the last read of the feed began, for the pass after it, which has them start.
    private var heldBeforeRead: [String: Int] = [:]
    /// The contacts with an Allowance of whom the wallet couldn't tell in the last pass whether it keeps them, so what they ask for waits.
    private var unclear: Set<Data> = []
    /// Those it didn't keep at the last look or in the last pass.
    private var notKept: Set<Data> = []
    /// Those who are gone though the wallet can have them still, as Paykit may have to send the removal again.
    private var unsentRemovals: Set<Data> = []
    /// Those who are gone though that couldn't be written down, so their Allowances wouldn't start anew once they are back. They are paid
    /// nothing until it is, with the next change of the file. They belong to that file, see `forgetRemovals`.
    private var unnotedRemovals: Set<Data> = []
    /// Whose deletion is under way here, and how many of them are. The wallet has them until it ends.
    private var leaving: [Data: Int] = [:]
    private var lastAllowances = PaykitLastListed<Data, AllowanceView>(id: \.record)
    /// The contacts with an Allowance this wallet pays under, as last listed, also while it is closed for the background.
    private var paidContacts: Set<Data> = []
    private var looks = Looks()
    /// How often Allowances may have been turned on since the app started.
    private var switches = 0
    /// Asked for the open request each time, so none stays the user's here once its sheet is gone.
    private weak var sheets: PaykitRequestSheets?

    init(
        wallet: @escaping @Sendable () async -> PaykitAutomaticPaymentsWallet? = { await PaykitWalletService.shared.nativeWallet },
        file: PaykitStateFile<PaykitAutomaticPaymentState> = .live,
        journal: PaykitMethodJournal = .live,
        isEnabled: @escaping @Sendable () -> Bool = { PaykitFeatureFlags.areAllowancesEnabled },
        isAppActive: @escaping @Sendable () async -> Bool = { @MainActor in UIApplication.shared.applicationState == .active },
        isSignedIn: @escaping @Sendable () async -> Bool = { @MainActor in PaykitAutomaticPayments.isSignedIn },
        canPay: @escaping @Sendable (UInt64) async -> Bool = { @MainActor in PaykitAutomaticPayments.canPayNow($0) },
        canPayWithFee: (@Sendable (UInt64) async -> Bool)? = nil,
        areSpendingRailsSettled: @escaping @Sendable () async -> Bool = { false },
        isBalanceConfirmedShort: @escaping @Sendable (UInt64) async -> Bool = { _ in false },
        isNodeRunning: @escaping @Sendable () async -> Bool = { true },
        paymentChecks: @escaping @Sendable () throws -> [PaykitPaymentCheck] = { [] },
        insufficientBalanceNotifier: InsufficientBalanceNotifier = .noop,
        walletBusy: @escaping @Sendable () -> Bool = { false },
        allowanceChecked: @escaping @Sendable () -> Void = {},
        currentIdentity: @escaping @Sendable () -> String? = { PaykitWalletService.openWalletIdentity },
        isStoreLost: @escaping @Sendable () -> Bool = { PaykitWalletService.isStoreLost },
        isOwnKeyHeldBack: @escaping @Sendable () -> Bool = { PaykitSessionRefusal.isNotedForOwnPubky() },
        isListedDeleted: @escaping @Sendable (_ peer: Data) -> Bool = { peer in
            // The wallet closes, as for a sign-out, so only it can tell.
            guard let owner = PaykitWalletService.openWalletIdentity else { return true }
            return DeletedContacts().contains(peer, of: owner)
        },
        wasReadToEnd: @escaping @Sendable (_ wallet: PaykitAutomaticPaymentsWallet) -> Bool = { PaykitWalletRequests.shared.wasReadToEnd($0) },
        pay: @escaping Pay = { request, record, sats, isDue in
            try await PaykitAutomaticPayments.waitingWithoutNode {
                try await PaykitWalletRequests.shared.payAutomatically(request, allowance: record, sats: sats, isDue: isDue)
            }
        },
        tell: @escaping @Sendable (PaykitAllowanceEvent) -> Void = { PaykitWalletAllowances.tell($0) },
        sendQueued: @escaping @Sendable () -> Void = { PaykitWalletService.sendPasses.ask() },
        readFeed: @escaping @Sendable () -> Void = { PaykitWalletService.readFeedNow() },
        awaited: PaykitAwaitedPayments = PaykitAwaitedPayments(),
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.wallet = wallet
        self.file = file
        self.journal = journal
        self.isEnabled = isEnabled
        self.isAppActive = isAppActive
        self.isSignedIn = isSignedIn
        self.canPay = canPay
        self.canPayWithFee = canPayWithFee ?? canPay
        self.areSpendingRailsSettled = areSpendingRailsSettled
        self.isBalanceConfirmedShort = isBalanceConfirmedShort
        self.isNodeRunning = isNodeRunning
        self.paymentChecks = paymentChecks
        self.insufficientBalanceNotifier = insufficientBalanceNotifier
        self.walletBusy = walletBusy
        self.allowanceChecked = allowanceChecked
        self.currentIdentity = currentIdentity
        self.isStoreLost = isStoreLost
        self.isOwnKeyHeldBack = isOwnKeyHeldBack
        self.isListedDeleted = isListedDeleted
        self.wasReadToEnd = wasReadToEnd
        self.pay = pay
        self.tell = tell
        self.sendQueued = sendQueued
        self.readFeed = readFeed
        self.awaited = awaited
        self.now = now
        self.sleep = sleep
    }

    // MARK: Feed

    /// A read of the feed brought requests from these contacts. If an Allowance with one of them pays, the lists wait for the pass that
    /// follows. It asks the wallet for nothing.
    func requestsCame(from contacts: [Data]) {
        guard lock.withLock({ !paidContacts.isDisjoint(with: contacts) }) else { return }
        awaited.expect()
    }

    /// Whether a payment under an Allowance is about to be made, so that the lists may wait.
    var isAnyAwaited: Bool {
        awaited.isAnyAwaited
    }

    /// Returns once no payment under an Allowance is about to be made, or after a while: for the lists the user didn't ask for just now.
    /// While a request is open to pay they don't wait, as they tell when it is over.
    func areMade() async {
        guard await openRequest() == nil else { return }
        await awaited.areMade()
    }

    /// As a read of the feed is answered. `afterReceive` can come much later, and Paykit knows by the answer all that the read brought,
    /// so a payment it holds back after that needs another read.
    func noteRead() {
        lock.withLock { readCount += 1 }
    }

    /// After each `receive` that reached the end of the feed. It runs beside the feed, which a payment that takes long
    /// would hold up. One pass at a time, and none once another phone took over. `version` is the `reconciliationVersion` that
    /// `isReconciled` is from, unless that is from now, and `gone` and `awaitingRead` are what `goneAtMs` and `awaitingRead` were
    /// before the read.
    @discardableResult
    func afterReceive(
        _ wallet: PaykitAutomaticPaymentsWallet, isReconciled: Bool, at version: Int? = nil, end: PaykitFeedReadEnd = .complete,
        keepsBatches: Bool = false, gone: [String: UInt64] = [:], awaitingRead: [String: Int] = [:]
    ) -> Task<Void, Never> {
        guard !PaykitWalletPause.shared.stands else {
            awaited.end()
            scheduleInsufficientBalanceNotices(wallet: wallet, epoch: lock.withLock { noticeEpoch })
            return Task {}
        }
        return lock.withLock {
            let isCurrent = version == nil || version == reconciliationsAwaited
            let before = reconciled
            reconciled = isReconciled && isCurrent ? wallet as AnyObject : nil
            if deferredNotices?.wallet !== reconciled {
                deferredNotices = nil
            }
            if before !== reconciled {
                keptFailures.removeAll()
            }
            isAnswerDeferred = end == .deferred
            self.keepsBatches = keepsBatches
            goneBeforeRead = end == .complete ? gone : [:]
            // Whether a request from before can still be missing is asked for each contact, as what others wait for says nothing of it.
            heldBeforeRead = end.isAtEnd ? awaitingRead : [:]
            return startPass(wallet)
        }
    }

    /// Called with the lock held.
    private func startPass(_ wallet: PaykitAutomaticPaymentsWallet) -> Task<Void, Never> {
        if let pass, !pass.isCancelled {
            isAnotherPassDue = true
            return pass
        }
        let stopped = pass
        let next = Task {
            await stopped?.value
            await self.runPasses(wallet)
        }
        pass = next
        return next
    }

    /// The app is in front again, the user is signed in, the node can pay again or an Allowance changed: what waited for that is
    /// paid without waiting for the feed's next read. A wallet whose first read isn't done yet pays after it.
    @discardableResult
    func payWaiting() async -> Task<Void, Never>? {
        let epoch = lock.withLock { noticeEpoch }
        guard let wallet = await wallet() else { return nil }
        if !PaykitWalletPause.shared.stands, let pass = lock.withLock({ reconciled === wallet as AnyObject ? startPass(wallet) : nil }) {
            return pass
        }
        scheduleInsufficientBalanceNotices(wallet: wallet, epoch: epoch)
        return nil
    }

    /// What Spark can send changed; nil while it can't pay. Once it can, or can send more, what waited for that is paid: on a
    /// wallet without channels also with the node still off, and with the node on, as that may have started first.
    @discardableResult
    func sparkSendableChanged(from before: UInt64?, to now: UInt64?) async -> Task<Void, Never>? {
        guard let now, before.map({ now > $0 }) ?? true else { return nil }
        return await payWaiting()
    }

    /// Whether anything may be paid from `wallet`: Paykit accounted for all that was paid before it opened, or before its account
    /// started again.
    func isReconciled(_ wallet: PaykitAutomaticPaymentsWallet) -> Bool {
        lock.withLock { reconciled === wallet as AnyObject }
    }

    /// The server lost the account, or it started again: nothing is tried before a read that ends after this finds it reconciled.
    func awaitReconciliation() {
        lock.withLock {
            reconciled = nil
            reconciliationsAwaited += 1
            deferredNotices = nil
            keptFailures.removeAll()
        }
    }

    /// Rises with each `awaitReconciliation`.
    var reconciliationVersion: Int {
        lock.withLock { reconciliationsAwaited }
    }

    /// The payment sheet of a request opened or closed. While it is open the request is the user's, as in 3.2, and once it
    /// closes it is paid if an Allowance still covers it.
    @MainActor
    func requestSheetChanged(in sheets: PaykitRequestSheets) {
        let open = sheets.openRequest
        lock.withLock {
            self.sheets = sheets
            isRequestOpen = open != nil
            if let open {
                openings[open.key, default: 0] += 1
            }
        }
        if let open {
            let key = open.key
            let epoch = lock.withLock { noticeEpoch }
            Task { await removeNotices([key], epoch: epoch) }
            return awaited.end()
        }
        Task { await payWaiting() }
    }

    private func openRequest() async -> RequestId? {
        let shown = lock.withLock { sheets }
        return await shown?.openRequest
    }

    /// The wallet closes: no further payment starts. One under way goes on, and the close waits for it with `ended`.
    func stop() {
        defer { awaited.end() }
        let cancelled = lock.withLock {
            pass?.cancel()
            isAnotherPassDue = false
            noticeEpoch += 1
            deferredNotices = nil
            keptFailures.removeAll()
            postedCheckQueued = false
            noticeTask = nil
            monthlyChecks.removeAll()
            defer { noticeWork.removeAll() }
            reconciled = nil
            goneBeforeRead = [:]
            heldForRead = [:]
            heldBeforeRead = [:]
            unclear.removeAll()
            notKept.removeAll()
            return Array(noticeWork.values)
        }
        for task in cancelled {
            task.cancel()
        }
    }

    /// As `stop`, for a wallet whose identity leaves: the lists empty at once, whatever its feed or a pass that still ends tells of.
    func identityLeaves() {
        stop()
        awaited.identityLeaves()
    }

    func walletOpened() {
        awaited.walletOpened()
    }

    /// Only a payment can hold up close. Notice work is cancelled at stop and
    /// an old wallet answer cannot write or deliver in a new epoch.
    func ended() async {
        await lock.withLock { pass }?.value
    }

    /// Waits for any scheduled insufficient-balance notice evaluation to settle. Used by tests.
    func waitForInsufficientBalanceNotices() async {
        while let current = lock.withLock({ noticeTask }) {
            await current.value
            if lock.withLock({ noticeTask == nil || noticeTask == current }) {
                break
            }
        }
    }

    /// Coalesce funding updates until the check starts. A change during the check still gets another turn.
    func recheckPostedNotices() {
        let epoch = lock.withLock { () -> Int? in
            guard !postedCheckQueued else { return nil }
            postedCheckQueued = true
            return noticeEpoch
        }
        guard let epoch else { return }
        enqueueNoticeWork(epoch: epoch, onRelease: true) { [weak self] in
            guard let self else { return }
            lock.withLock {
                if self.noticeEpoch == epoch {
                    self.postedCheckQueued = false
                }
            }
            guard isCurrentNoticeEpoch(epoch), let wallet = await wallet() else { return }
            await evaluateNotices(wallet: wallet, epoch: epoch, withdrawOnly: true)
        }
    }

    /// Insufficient-balance notice check triggered when Spark settles without increased funds. Serialized
    /// through the same `noticeTask` queue as ordinary checks so an older empty snapshot cannot cancel a newer alert.
    /// Never starts payments, limit-reached handoffs, or proof sends.
    func checkInsufficientBalanceNotices() async {
        let epoch = lock.withLock { noticeEpoch }
        guard !Task.isCancelled, let wallet = await wallet(), isCurrentNoticeEpoch(epoch) else { return }
        let task = enqueueNoticeWork(epoch: epoch) { [weak self] in
            guard let self, !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
            await runSerializedNoticeCheck(wallet: wallet, epoch: epoch)
        }
        await task?.value
    }

    /// A sign-out or a wipe: the next identity's requests start afresh. The same one can sign in again, so the removals that aren't sent
    /// or written down stay, see `forgetRemovals`.
    func reset() {
        stop()
        lock.withLock {
            paidContacts.removeAll()
            handedBack.removeAll()
            leftForGood.removeAll()
            toldLeft.removeAll()
            notifiedInsufficientBalance.removeAll()
            allowanceHeldAt.removeAll()
            deferred.removeAll()
        }
    }

    /// The store went, or the next one is another identity's: the removals that aren't sent or written down go with it.
    func forgetRemovals() {
        lock.withLock {
            unsentRemovals.removeAll()
            unnotedRemovals.removeAll()
        }
    }

    func isNotResumed(_ record: Data) -> Bool {
        lock.withLock { notResumed.contains(record) }
    }

    /// The Allowance `record` pays nothing any more. What it covered is the user's now, so it may open, which is told once.
    func setNotResumed(_ record: Data) {
        guard lock.withLock({ notResumed.insert(record).inserted }) else { return }
        Self.notifyHandedBack()
    }

    /// The executor of the Allowance `record`, or of every one, may resume again.
    func clearNotResumed(_ record: Data? = nil) {
        lock.withLock {
            if let record {
                notResumed.remove(record)
            } else {
                notResumed.removeAll()
            }
        }
    }

    private func runPasses(_ wallet: PaykitAutomaticPaymentsWallet) async {
        var isDue = true
        while isDue {
            await awaited.during {
                do {
                    try await payRequests(wallet)
                } catch {
                    Logger.warn("Automatic payments not made: \(PaykitWalletService.describe(error))", context: Self.context)
                }
            }
            resumeDeferredNotices()
            isDue = lock.withLock {
                guard !Task.isCancelled else { return false }
                defer { isAnotherPassDue = false }
                if !isAnotherPassDue {
                    pass = nil
                }
                return isAnotherPassDue
            }
        }
    }

    private func payRequests(_ wallet: PaykitAutomaticPaymentsWallet) async throws {
        let (isReconciled, epoch, gone, startable) = lock.withLock {
            defer { (goneBeforeRead, heldBeforeRead) = ([:], [:]) }
            return (reconciled === wallet as AnyObject, noticeEpoch, goneBeforeRead, heldBeforeRead)
        }
        let known = notedRequests
        // The requests first: one that arrives in between with its Allowance then waits for the next pass, instead of looking as if
        // no Allowance covered it.
        var requests = try await reads.requests(of: wallet)
        // So the Allowances of whoever is back can start anew.
        noteUnnotedRemovals()
        var paying = try await allowancesNotingGone(wallet)
        var held: Set<String> = []
        var asked: Set<Data> = []
        while case let new = try unstarted(paying.allowances).filter({ !asked.contains($0.record) }), !new.isEmpty {
            asked.formUnion(new.map(\.record))
            let waiting = try await awaitingMessages(new, of: wallet)
            held.formUnion(waiting)
            guard waiting.count < new.count else { break }
            // What is there as an Allowance starts stays the user's, also what a read still under way has brought by now. Read after
            // the question, so all that was judged until then is there.
            requests = try await wallet.requests().listed()
            paying = try await allowancesNotingGone(wallet)
        }
        let isAnswerDeferred = lock.withLock { self.isAnswerDeferred }
        // A message that waits puts nothing off for the requests of contacts it isn't from.
        let early = try isAnswerDeferred ? Self.decided(among: requests, paying: paying, in: lock.withLock { try file.load() }) : []
        guard !Task.isCancelled, !PaykitWalletPause.shared.stands else { return }
        try noteStarts(
            &paying, requests: requests, known: known, gone: gone, startable: startable.filter { !held.contains($0.key) },
            leavesOpen: isAnswerDeferred, early: early
        )
        let isAnyDecided = lock.withLock {
            defer { unclear = paying.unclear }
            return !unclear.isSubset(of: paying.unclear)
        }
        if isAnyDecided {
            // What a contact who is gone asks for is the user's to pay, and waited for the answer.
            Self.notifyHandedBack()
        }
        let isUserHere = await isUserHere()
        let openRequest = await openRequest()
        var payable: [Candidate] = []
        for candidate in try candidates(requests.entries, allowances: paying.allowances) {
            if candidate.request.id == openRequest {
                continue
            }
            if candidate.allowances.isEmpty {
                // Above what one payment may ever be, the user is asked at once rather than when the node is ready.
                await reachLimit(candidate)
            } else if isUserHere, isReconciled, !isOwnKeyHeldBack(), !candidate.usable.isEmpty, await canPay(candidate.sats) {
                payable.append(candidate)
            } else {
                Logger.info("A covered request waits until this wallet can pay it", context: Self.context)
            }
        }
        var failedInsufficient: [InsufficientFailure] = []
        let hasBegun = await payInTurn(payable, failedInsufficient: &failedInsufficient)
        if hasBegun, !Task.isCancelled {
            // So the proofs don't wait for the feed's next read or notification I/O.
            sendQueued()
        }
        lock.withLock {
            guard noticeEpoch == epoch, reconciled === wallet as AnyObject else { return }
            for failure in failedInsufficient {
                keptFailures[failure.request.key] = failure
            }
        }
        scheduleInsufficientBalanceNotices(wallet: wallet, epoch: epoch)
    }

    /// Those the file says anything of by now, none while it can't be read.
    private var notedRequests: Set<String> {
        guard let state = try? lock.withLock({ try file.load() }) else { return [] }
        return state.manualRequests
            .union((state.coveredBefore ?? [:]).keys)
            .union(state.insufficientBalanceNotified ?? [])
    }

    /// Without the user in front of the app, iOS could stop it in the middle of a payment. And the wallet opens and reads before
    /// the user is signed in again, while the app doesn't show them as such yet.
    private func isUserHere() async -> Bool {
        guard await isAppActive() else { return false }
        return await isSignedIn()
    }

    /// Whether Paykit took on any of the payments, whatever came of it.
    private func payInTurn(
        _ payable: [Candidate],
        failedInsufficient: inout [InsufficientFailure]
    ) async -> Bool {
        var hasBegun = false
        startPaying(payable)
        defer { stopPaying() }
        for candidate in payable {
            // A payment can take a while, and Allowances can be turned off, the app left or the wallet restored on another phone
            // meanwhile.
            guard !Task.isCancelled, isEnabled(), await isUserHere(), !PaykitWalletPause.shared.stands else { break }
            let key = candidate.request.id.key
            let end = await payCandidate(candidate, failedInsufficient: &failedInsufficient)
            hasBegun = hasBegun || end == .begun
            let beganToWait = lock.withLock {
                due.remove(key)
                defer { deferred[key] = end == .deferred ? deferred[key] ?? now() : nil }
                return end == .deferred && deferred[key] == nil
            }
            Self.notifyRequestsChanged()
            if beganToWait {
                notifyAfterHiddenWait()
            }
            // However it ended, as a payment can take long enough for the contact to be gone and back before the next pass.
            if await noteRemoval(of: candidate.request.id.payee) {
                // What a deleted contact asks for is the user's to pay.
                Self.handBacks.send()
            }
        }
        return hasBegun
    }

    /// Nothing else tells the lists that a request has waited long enough to show, as while no read goes through.
    private func notifyAfterHiddenWait() {
        Task { [sleep] in
            await sleep(.seconds(Self.hiddenWait))
            Self.notifyRequestsChanged()
        }
    }

    private func startPaying(_ payable: [Candidate]) {
        awaited.pays(!payable.isEmpty)
        let hidesOthers = lock.withLock {
            let hidden = Set(deferred.keys)
            due = Set(payable.map(\.request.id.key))
            // One that now waits for the node, or whose Allowance ended, shows again.
            deferred = deferred.filter { due.contains($0.key) }
            return due != hidden
        }
        if hidesOthers {
            Self.notifyRequestsChanged()
        }
    }

    /// What a pass that stopped early leaves unpaid shows again.
    private func stopPaying() {
        let hidMore = lock.withLock {
            defer { due.removeAll() }
            return !due.isEmpty
        }
        if hidMore {
            Self.notifyRequestsChanged()
        }
    }

    private enum CandidateEnd {
        /// Paykit took the payment on.
        case begun
        /// It waits for the next read.
        case deferred
        case notPaid
    }

    private func payCandidate(
        _ candidate: Candidate,
        failedInsufficient: inout [InsufficientFailure]
    ) async -> CandidateEnd {
        let (request, sats) = (candidate.request, candidate.sats)
        let openings = openings(of: request.id.key)
        for allowance in candidate.usable {
            guard !Task.isCancelled else { return .notPaid }
            let pauseVersion = PaykitWalletPause.shared.version
            do {
                // A task of its own, as a payment is never cut short by a pass that was stopped, nor by the user leaving the app.
                let payment = Task {
                    try await BackgroundTime.during("paykit automatic payment") {
                        try await pay(request, allowance.record, sats) {
                            await self.isDue(request.id, sats: sats, under: allowance.record)
                        }
                    }
                }
                switch try await payment.value {
                case let .refused(code)
                    where !Self.waitingCodes.contains(code) && isStoppedBeforeItBegan(request.id, isPaused: code == "paused"):
                    return .notPaid
                case .refused(code: "allowance_limit"):
                    continue
                case let .refused(code) where Self.waitingCodes.contains(code):
                    return .deferred
                // A record that couldn't be read can look like that, so it is asked for once more after the next read.
                case .refused(code: "allowance_execution_held") where !isStillHeld(request.id):
                    return .deferred
                case let .outcome(outcome):
                    if PaykitOutcomeRank(outcome) == .failed {
                        handBack(candidate, forGood: true)
                        if case let .failed(attemptId, _) = outcome,
                           (try? journal.attempt(attemptId))?.failureReason == PaykitWalletPaymentMethod.balanceTooLow
                        {
                            failedInsufficient.append(InsufficientFailure(
                                request: request.id, sats: sats, record: allowance.record, openings: openings
                            ))
                        }
                    }
                    return .begun
                case .unknown:
                    return .begun
                case let .refused(code):
                    Logger.warn("A covered request stays the user's to pay: code=\(code)", context: Self.context)
                    handBack(candidate, forGood: ["destination", "destination_changed"].contains(code))
                case nil, .mayBePaid:
                    break
                }
            } catch where Self.isWait(error) {
                return .deferred
            } catch {
                let isPaused = PaykitWalletPause.shared.isTold(by: error, at: pauseVersion)
                guard !isStoppedBeforeItBegan(request.id, isPaused: isPaused) else { return .notPaid }
                Logger.warn("A covered request stays the user's to pay: \(PaykitWalletService.describe(error))", context: Self.context)
                handBack(candidate, forGood: false)
            }
            return .notPaid
        }
        // Another Allowance that covers it can't be used just now, so it waits for that one.
        guard candidate.usable.count == candidate.allowances.count else { return .notPaid }
        await reachLimit(candidate)
        return .notPaid
    }

    /// Whether a later read can lift what `error` names. Only what comes before Paykit is told to pay is thrown.
    private static func isWait(_ error: Error) -> Bool {
        switch error {
        case PaykitRequestsError.recordsNotListed: true
        case let WalletError.Recovery(failure), let WalletError.RetryLater(failure), let WalletError.OutcomeUnknown(failure):
            waitingCodes.contains(failure.code())
        default: false
        }
    }

    /// Whether the wallet closes, iOS took its store or Paykit refused for a pause, with no payment of the request begun, so its
    /// answer comes from that alone. The next open wallet goes on with the request then. Once one was begun it never does: the
    /// user may have paid that invoice or address from elsewhere, and a second payment can get another one.
    private func isStoppedBeforeItBegan(_ id: RequestId, isPaused: Bool) -> Bool {
        guard isPaused || Task.isCancelled || isStoreLost() else { return false }
        return (try? attempted().contains(PaykitIncomingRequest.ID(request: id).journalKey)) == false
    }

    /// The requests a payment was ever begun for, whatever became of it.
    private func attempted() throws -> Set<String> {
        try Set(journal.attempts().compactMap(\.paysFor))
    }

    /// Asked right before Paykit is told to pay, since a payment can wait for another one, which can spend what this one
    /// needs: whether the Allowance `record` may still pay the request, as both are now, the wallet can, and the user doesn't
    /// have its payment sheet open.
    private func isDue(_ id: RequestId, sats: UInt64, under record: Data) async -> Bool {
        guard isEnabled(), !isOwnKeyHeldBack(), await canPay(sats), let wallet = await wallet() else { return false }
        do {
            let paying = try await payingAllowances(wallet).allowances
            guard let request = try await wallet.requestNow(id), await openRequest() != id else { return false }
            // Last, as the user can delete the contact while the rest waits for the wallet, and leave the app while the server is asked.
            guard try await isContactNow(id.payee, wallet) == true, await isUserHere(), !isLeaving(id.payee) else { return false }
            // By what is noted now, as the contact can be gone and back since.
            return try candidates([request], allowances: paying).first?.usable.contains { $0.record == record } == true
        } catch {
            let reason = PaykitWalletService.describe(error)
            Logger.warn("A covered request not checked again: \(reason)", context: Self.context)
            return false
        }
    }

    /// Whether the request can still be paid, and the user neither began to nor declined it. One declined offline stays open until
    /// that is sent.
    private func isOpen(_ id: RequestId) async -> Bool {
        guard !lock.withLock({ leftForGood.contains(id.key) }), let request = await (try? wallet()?.requestNow(id)) else { return false }
        return request.status == .open && !request.manualOnly
    }

    private func reachLimit(_ candidate: Candidate) async {
        // It can be over by now, or the user's own.
        let isOpen = await isOpen(candidate.request.id)
        // It waits for that one then. Also while records can be missing: Paykit can still tell of the one request, but not of all Allowances.
        let isPaidByAnother = await isPaidByAnother(candidate)
        // Last, as the user can delete the contact, another phone take over and the wallet close while the request is looked at
        // again. Also for one that is over: the contact can be back before the next pass.
        guard await !noteRemoval(of: candidate.request.id.payee, asksServer: true), isOpen, !isPaidByAnother,
              !PaykitWalletPause.shared.stands, !Task.isCancelled
        else { return }
        handBack(candidate, forGood: true)
        guard isEnabled(), let counterparty = try? PaykitWalletContacts.publicKey(candidate.request.id.payee) else { return }
        tell(.limitReached(counterparty: counterparty, sats: candidate.sats))
    }

    /// Whether an Allowance the request wasn't tried under pays it, as they are listed by now: at once, or when Paykit can read it again
    /// or has checked its acceptance. Also when that can't be told now.
    private func isPaidByAnother(_ candidate: Candidate) async -> Bool {
        guard let wallet = await wallet() else { return true }
        do {
            let paying = try await payingAllowances(wallet)
            // One that is left out isn't known here after a restart.
            guard paying.hasAllThatOpen else { return true }
            let state = try lock.withLock { try file.load() }
            let tried = Set(candidate.usable.map(\.record))
            return Self.payers(paying, in: state).contains {
                !tried.contains($0.record) && Self.covers($0, candidate.request, in: state) && Self.fits(candidate.sats, $0)
            }
        } catch {
            Logger.warn("The Allowances not looked at again: \(PaykitWalletService.describe(error))", context: Self.context)
            return true
        }
    }

    /// Whether the contact is deleted or blocked, or that can't be told now. One who is gone is noted, since they can be back before the
    /// next pass. `asksServer` as in `isContactNow`.
    private func noteRemoval(of peer: Data, asksServer: Bool = false) async -> Bool {
        guard let wallet = await wallet() else { return true }
        do {
            guard let isContact = try await asksServer ? isContactNow(peer, wallet) : isContact(peer, wallet) else { return true }
            if !isContact {
                try noteGone(peer)
            }
            return !isContact
        } catch {
            Logger.warn("A contact not checked again: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        return true
    }

    /// The contact is deleted or blocked, so every Allowance with them starts anew once they are back. It reads none of them, and
    /// throws when it can't be kept: they mustn't come back then.
    ///
    /// `isUnsent` when the wallet may have them until Paykit has sent the removal again.
    func noteGone(_ peer: Data, isUnsent: Bool = false) throws {
        // No Allowance holds back what they ask for any more.
        defer { Self.notifyRequestsChanged() }
        let epoch = try lock.withLock {
            if isUnsent {
                unsentRemovals.insert(peer)
            }
            unnotedRemovals.insert(peer)
            try writeState()
            return noticeEpoch
        }
        Task { await clearInsufficientBalance(forPeer: peer, epoch: epoch) }
    }

    private func noteUnnotedRemovals() {
        lock.withLock {
            guard !unnotedRemovals.isEmpty else { return }
            try? writeState()
        }
    }

    /// The wallet saved them as a contact.
    func noteKept(_ peer: Data) {
        lock.withLock { _ = unsentRemovals.remove(peer) }
    }

    /// The wallet listed its contacts anew, and has `peers`. Paykit sent the removal of whoever isn't there any more, and who was gone
    /// or unclear in the last pass can be a contact now.
    func noteContacts(_ peers: Set<Data>) {
        let mayAnyBeBack = lock.withLock {
            unsentRemovals.formIntersection(peers)
            return !peers.subtracting(unsentRemovals).isDisjoint(with: notKept.union(unclear).union(unnotedRemovals))
        }
        if mayAnyBeBack {
            // Their Allowances start anew before the contact asks for something.
            Task { await payWaiting() }
        }
    }

    /// Before the user's deletion of a contact and after it, however it ended. Paykit would send the removal ahead of a payment
    /// made meanwhile, so what they ask for waits.
    func noteLeaving(_ peer: Data, isUnderWay: Bool) {
        lock.withLock {
            let others = (leaving[peer] ?? 0) + (isUnderWay ? 1 : -1)
            leaving[peer] = others > 0 ? others : nil
        }
    }

    /// Whether the user's deletion of them is under way here, or Paykit may still have to send it.
    func isBeingDeleted(_ peer: Data) -> Bool {
        let isListedDeleted = isListedDeleted(peer)
        return lock.withLock { leaving[peer] != nil || isListedDeleted && unsentRemovals.contains(peer) }
    }

    /// Whether the user deletes or deleted them here, without a question to the wallet.
    private func isLeaving(_ peer: Data) -> Bool {
        isBeingDeleted(peer) || lock.withLock { unnotedRemovals.contains(peer) }
    }

    /// Whether the wallet keeps them as a contact, which alone has it pay them by itself. Nil while it can't tell: what they ask for
    /// waits then, and nothing is noted. It answers from what it has read, so until a read got to the end of the feed another device can
    /// have added one it doesn't keep. It has a deleted one until the removal went out, and pays nothing before.
    private func isContact(_ peer: Data, _ wallet: PaykitAutomaticPaymentsWallet) async throws -> Bool? {
        // Before the wallet answers, as a read can end meanwhile.
        let isReadToEnd = wasReadToEnd(wallet)
        let kept = try await wallet.keptPeer(peer: peer)
        // After it, as the user can delete them meanwhile. The list comes with the wallet backup, and an older one also has those who were
        // saved again.
        let isListedDeleted = isListedDeleted(peer)
        return lock.withLock {
            guard !unnotedRemovals.contains(peer), !isListedDeleted || !unsentRemovals.contains(peer) else { return false }
            return switch kept {
            case .kept: isListedDeleted && (keepsBatches || leaving[peer] != nil) ? nil : true
            case .blocked: false
            case .notKept: isReadToEnd ? false : nil
            case .unknown: nil
            }
        }
    }

    /// Pure read-only contact check for informational notice evaluation (never calls `noteGone`).
    private func isContactForNotice(_ peer: Data, _ wallet: PaykitAutomaticPaymentsWallet, epoch: Int) async throws -> Bool {
        guard isCurrentNoticeEpoch(epoch), try await isContact(peer, wallet) == true, isCurrentNoticeEpoch(epoch) else { return false }
        guard isListedDeleted(peer) else { return true }
        guard await canStartNoticeCall(wallet, epoch: epoch),
              try await PaykitWalletContacts.allowList(of: wallet).peers.contains(where: { $0.pubky == peer && $0.kept }),
              isCurrentNoticeEpoch(epoch)
        else {
            return false
        }
        return try await isContact(peer, wallet) == true
    }

    /// `isContact` right before a payment or a decision for good. The server is asked about one on the list of deleted contacts, as
    /// another phone can have deleted them since the wallet last read its contacts.
    private func isContactNow(_ peer: Data, _ wallet: PaykitAutomaticPaymentsWallet) async throws -> Bool? {
        let isKept = try await isContact(peer, wallet)
        guard isKept == true, isListedDeleted(peer) else { return isKept }
        guard try await PaykitWalletContacts.allowList(of: wallet).peers.contains(where: { $0.pubky == peer && $0.kept }) else {
            try noteGone(peer)
            return false
        }
        // The user can have deleted them here meanwhile.
        return try await isContact(peer, wallet)
    }

    // MARK: What is paid

    /// Which of these requests an Allowance pays or may still pay.
    func coverage() async -> @Sendable ([OneTimeRequest]) -> Covered {
        guard let wallet = await wallet() else { return { _ in Covered() } }
        do {
            let paying = try await payingAllowances(wallet)
            return { self.covered(among: $0, allowances: paying.allowances + paying.leftOut) }
        } catch {
            Logger.warn("Allowances not read for the requests: \(PaykitWalletService.describe(error))", context: Self.context)
            return { _ in Covered() }
        }
    }

    private func covered(among requests: [OneTimeRequest], allowances: [AllowanceView]) -> Covered {
        do {
            let candidates = try Set(candidates(requests, allowances: allowances).map(\.request.id))
            let (dueKeys, deferredSince) = lock.withLock { (due, deferred) }
            let date = now()
            let hidden = candidates.filter { deferredSince[$0.key] != nil }.union(requests.map(\.id).filter { dueKeys.contains($0.key) })
                .filter { deferredSince[$0.key].map { date.timeIntervalSince($0) < Self.hiddenWait } ?? true }
            return Covered(hidden: hidden, waiting: candidates.subtracting(hidden))
        } catch {
            Logger.warn("Covered requests not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return Covered()
        }
    }

    /// Before Paykit hears the user's yes to an Allowance, or to the payments of the one with this `record` going on: what is
    /// open by then stays theirs to pay, whatever its contact's clock says and also if the app ends right after. When that can't be
    /// kept it throws, and the yes isn't given.
    func leaveOpenRequests(resuming record: Data? = nil) async throws {
        if let record {
            try mutateState { $0.stoppedAllowances.insert(record.hex) }
        }
        guard let wallet = await wallet() else { return }
        let known = notedRequests
        // The requests first: one can arrive together with another Allowance that covers it, which is there then as well.
        let requests = try await wallet.requests().listed()
        var paying = try await payingAllowances(wallet)
        _ = try await awaitingMessages(unstarted(paying.allowances), of: wallet)
        try noteStarts(&paying, requests: requests, known: known)
    }

    /// Since when contacts are gone, for a read of the feed that begins now. `afterReceive` gets it back with what the read brought.
    var goneAtMs: [String: UInt64] {
        (try? lock.withLock { try file.load() })?.goneAtMs ?? [:]
    }

    /// The Allowances that start anew once the feed was read to its end, by record in hex, for a read that begins now. `afterReceive`
    /// gets them back with what the read brought.
    var awaitingRead: [String: Int] {
        lock.withLock { heldForRead }
    }

    /// Before a switch that may turn Allowances on: they pay only what is asked for from then on, also where nothing was read
    /// while they were off.
    func noteSwitch() {
        guard !isEnabled() else { return }
        lock.withLock { switches += 1 }
        do {
            try mutateState { $0.enabledAtMs = now().paykitMs }
        } catch {
            Logger.warn("The start of Allowances not noted: \(error)", context: Self.context)
        }
    }

    /// Notes since when each Allowance pays, and leaves the open requests none covers yet to the user, who may have seen them for
    /// a decision. While Paykit can't read every Allowance, a contact it lists none for that may pay can have one all the same,
    /// so its requests aren't decided yet. Of the contacts who were `gone` before a read that brought all there is, those without an
    /// Allowance are forgotten, as nothing starts anew with them. One gone again since stays.
    ///
    /// One that starts anew does only if it is `startable`: a read of the feed that began once it was there got to the end, so what the
    /// contact asked for before is there and stays the user's, whatever their clock says. Any other waits for such a read, also one that
    /// stopped again since: that read, which can be followed twice, says nothing of its new start. Those the contact accepted start anew
    /// too once a look before a read didn't count. With `leavesOpen` nothing is decided yet for the other contacts, as an Allowance whose
    /// answer still waits may cover their requests.
    ///
    /// What is there as one starts anew is never paid under it, also where another Allowance covers that already.
    private func noteStarts(
        _ paying: inout Paying, requests: OneTimeRequestList, known: Set<String>, gone: [String: UInt64] = [:], startable: [String: Int] = [:],
        leavesOpen: Bool = false, early: Set<String> = []
    ) throws {
        let nowMs = now().paykitMs
        var isAnyStopped = false
        var isAnyToRead = false
        try mutateState { state in
            let new = Set(paying.allowances.filter { Self.isNew($0, in: state) }.map(\.record.hex))
            if !new.isSubset(of: state.stoppedAllowances),
               looks.missed > 0 || state.hasMissedLook == true || FileManager.default.fileExists(atPath: wakeCheck.path)
            {
                state.stoppedAllowances.formUnion(new)
                isAnyStopped = true
            }
            let startingAnew = Set(paying.allowances.filter { Self.start(of: $0, in: state) == nil }.map(\.record.hex))
            let held = startingAnew.filter { startable[$0] == nil || startable[$0] != heldForRead[$0] }
            paying.hold(held)
            isAnyToRead = !held.isSubset(of: heldForRead.keys)
            lastWait += 1
            heldForRead = held.reduce(into: [:]) { $0[$1] = heldForRead[$1] ?? lastWait }
            let running = Set(paying.allowances.map(\.record.hex))
            let isHeld = { [paying] in !paying.isWhole || paying.listed.contains($0) }
            let contacts = Set(paying.contacts.map(\.hex))
            let last = state
            let starting = Set(paying.allowances.filter { startingAnew.contains($0.record.hex) }.map(\.counterparty))
            // Those of a blocked contact are open again once it is unblocked, and one that isn't recorded yet once it is.
            for request in requests.entries where [.open, .blocked, .unrecorded].contains(request.status) {
                let (key, contact) = (request.id.key, request.id.payee)
                guard !leavesOpen || starting.contains(contact) else { continue }
                // One whose acceptance Paykit checks again pays nothing until that is over, and then goes on.
                let covering = Self.payers(paying, in: last).filter { Self.covers($0, request, in: last) }
                if !covering.isEmpty, starting.contains(contact) {
                    state.coveredBefore = (state.coveredBefore ?? [:]).merging([key: Set(covering.map(\.record.hex))]) { $1 }
                } else if covering.isEmpty, paying.hasAllThatOpen || paying.contacts.contains(contact) {
                    state.manualRequests.insert(key)
                }
            }
            guard !leavesOpen else {
                state.manualRequests.formUnion(early)
                state.stoppedAllowances = state.stoppedAllowances.subtracting(startingAnew).union(paying.stopped)
                state.startedAtMs.merge(startingAnew.subtracting(held).map { ($0, nowMs) }) { $1 }
                return
            }
            if requests.leftOut == 0 {
                let listedKeys = Set(requests.entries.map(\.id.key))
                // Only those noted before the list was read: a look before a read notes more meanwhile.
                let over = known.subtracting(listedKeys)
                state.manualRequests.subtract(over)
                state.coveredBefore = state.coveredBefore?.filter { !over.contains($0.key) }
                if var notified = state.insufficientBalanceNotified {
                    notified.subtract(over)
                    state.insufficientBalanceNotified = notified
                }
                notifiedInsufficientBalance.subtract(over)
            }
            let settled = Set(requests.entries.filter(Self.noticeEnded).map(\.id.key))
            if !settled.isEmpty {
                state.insufficientBalanceNotified?.subtract(settled)
                notifiedInsufficientBalance.subtract(settled)
            }
            // Also those that couldn't be written down before, and those that came after `requests` were read.
            state.manualRequests.formUnion(leftForGood)
            state.stoppedAllowances = last.stoppedAllowances.filter { isHeld($0) && !running.contains($0) }.union(paying.stopped)
            state.startedAtMs = last.startedAtMs.filter { isHeld($0.key) && !paying.stopped.contains($0.key) }
            for allowance in paying.allowances {
                state.startedAtMs[allowance.record.hex] = Self.start(of: allowance, in: last) ?? nowMs
            }
            state.goneAtMs = last.goneAtMs?.filter { !paying.isWhole || contacts.contains($0.key) || gone[$0.key] != $0.value }
        }
        if isAnyStopped {
            Self.notifyHandedBack()
        }
        if isAnyToRead {
            // Else the contact's first request would come with the next read, and be the user's.
            readFeed()
        }
    }

    /// The keys of the open requests that stay the user's though nothing may start yet: those no Allowance that may pay here covers, as
    /// their date doesn't tell that they were there before another one, the contact's clock can be ahead. One that stands still covers
    /// none, as it starts anew once it goes on. Also while a message of that contact waits, which can be their acceptance. None while
    /// Paykit can't read every open Allowance.
    private static func decided(
        among requests: OneTimeRequestList, paying: Paying, in state: PaykitAutomaticPaymentState
    ) -> Set<String> {
        Set(covering(requests, paying: paying, in: state).filter(\.value.isEmpty).keys)
    }

    /// The Allowances that may pay each open request here, by record in hex, by the keys of the requests; see `decided`.
    private static func covering(
        _ requests: OneTimeRequestList, paying: Paying, in state: PaykitAutomaticPaymentState
    ) -> [String: Set<String>] {
        guard paying.hasAllThatOpen else { return [:] }
        let mayYetPay = paying.mayYetPay.filter { !paying.stopped.contains($0.record.hex) }
        return requests.entries.filter { [.open, .blocked, .unrecorded].contains($0.status) }.reduce(into: [:]) { covering, request in
            covering[request.id.key] = Set(mayYetPay.filter { covers($0, request, in: state) }.map(\.record.hex))
        }
    }

    /// A read can bring an Allowance, and a running payment can hold up the pass over what the last one brought, or the app can have
    /// closed before it. So what is stored is looked at before each read: a request that no Allowance covers is the user's, see
    /// `decided`, and any other is paid only under those that cover it by now. False when that failed, or when an Allowance that can
    /// still open is left out, so the look doesn't count, see `beginRead`. A request the list leaves out doesn't keep it from counting:
    /// one that never opens would stop every Allowance for good.
    private func noteStored(_ wallet: PaykitAutomaticPaymentsWallet) async -> Bool {
        do {
            let requests = try await reads.requests(of: wallet)
            let state = try lock.withLock { try file.load() }
            // Where nothing waits for a decision, the Allowances aren't asked for.
            guard requests.entries.contains(where: {
                [.open, .blocked, .unrecorded].contains($0.status) && !state.manualRequests.contains($0.id.key)
                    && state.coveredBefore?[$0.id.key] == nil
            }) else { return true }
            let paying = try await allowancesNotingGone(wallet)
            guard paying.hasAllThatOpen else { return false }
            try mutateState { state in
                for (key, records) in Self.covering(requests, paying: paying, in: state) {
                    if records.isEmpty {
                        state.manualRequests.insert(key)
                    } else if !state.manualRequests.contains(key), state.coveredBefore?[key] == nil {
                        state.coveredBefore = (state.coveredBefore ?? [:]).merging([key: records]) { $1 }
                    }
                }
            }
            return true
        } catch {
            Logger.warn("The stored requests not looked at: \(PaykitWalletService.describe(error))", context: Self.context)
            return false
        }
    }

    /// Before each read of the feed, which `endRead` ends: it can judge a message that waited since the last one, and maybe no pass
    /// has looked meanwhile. This look counts only if every Allowance could be looked at, with Allowances on all the time, and no other
    /// read was under way as it began or before its own ended. After one that didn't count, the next one that does has each new Allowance
    /// start anew, unless a pass did before. That is also kept before the read goes on, as the app can close before the next look, and
    /// while nothing was looked at with Allowances off or the wallet paused, as the read can bring an acceptance all the same. Throws, and
    /// the read isn't made, when a look that didn't count can't be noted while something could be paid by itself.
    ///
    /// The look doesn't count for more than `isOneRead`: the second one can judge what the first one brought.
    func beginRead(of wallet: PaykitAutomaticPaymentsWallet, isOneRead: Bool = true) async throws {
        let woke = FileManager.default.fileExists(atPath: wakeCheck.path)
        let checkedWake = woke ? try? Data(contentsOf: wakeCheck) : nil
        let (isAlone, missed) = lock.withLock {
            let isAlone = looks.readsUnderWay == 0
            if !isAlone || woke {
                looks.missed += 1
            }
            looks.readsUnderWay += 1
            return (isAlone, looks.missed)
        }
        var isComplete = false
        var isClosed = false
        do {
            if isEnabled(), !PaykitWalletPause.shared.stands {
                let switchesBefore = lock.withLock { switches }
                let isStoredNoted = await noteStored(wallet)
                let isMissedBefore = try lock.withLock { try file.load() }.hasMissedLook == true
                let paying = try await allowancesNotingGone(wallet)
                _ = try await awaitingMessages(
                    unstarted(paying.allowances + paying.leftOut + paying.checked), of: wallet, startsAllAnew: missed > 0 || isMissedBefore
                )
                let wasEnabledSince = isEnabled() && lock.withLock { switches } == switchesBefore
                isComplete = isOneRead && isStoredNoted && wasEnabledSince && paying.hasAllThatOpen
            }
        } catch WalletError.Closed {
            // Nothing is written for a wallet that closed, as for a wipe.
            isClosed = true
        } catch {
            Logger.warn("Not known whether an Allowance has to wait: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        lock.withLock {
            if isAlone, isComplete {
                // Not those missed meanwhile.
                looks.missed -= missed
            } else {
                looks.missed += 1
            }
        }
        guard !isClosed, !isStoreLost() else { return }
        do {
            try mutateState { $0.hasMissedLook = looks.missed > 0 ? true : nil }
            // A wake is covered only after the stored requests and Allowances were checked and the result was saved.
            if let checkedWake, isAlone, isComplete, !Task.isCancelled, !isStoreLost() {
                PaykitWalletWake.clearWake(at: wakeCheck, checked: checkedWake)
            }
        } catch {
            // One whose content can't be decoded never gets better, and nothing is paid under an Allowance from it: stopping would
            // only hold back the requests the user pays by hand.
            guard !(error is DecodingError), lock.withLock({ looks.missed > 0 }), await mayAnyPay(wallet) else {
                return Logger.warn("Not noted that the Allowances were looked at: \(error)", context: Self.context)
            }
            // The read isn't made, so no `endRead` follows.
            endRead()
            throw error
        }
    }

    /// Whether the wallet lists an Allowance that this app executes and that may pay or is proposed, or can't list them all. Also while
    /// Allowances are off, as one accepted meanwhile pays once they are on again. Nothing is taken from the file, which may be the one
    /// that can't be read.
    private func mayAnyPay(_ wallet: PaykitAutomaticPaymentsWallet) async -> Bool {
        guard let appId = try? await wallet.appId(), let list = try? await Self.list(wallet) else { return true }
        return !list.hasAllThatOpen || list.entries.contains { Self.mayStillPay($0) && $0.isExecuted(by: appId) }
    }

    func endRead() {
        lock.withLock { looks.readsUnderWay -= 1 }
    }

    /// Runs the `edit` of the own record of `wallet`, before which Paykit can read the feed by itself, and more than once.
    func editingRecord<T>(of wallet: PaykitAutomaticPaymentsWallet, _ edit: () async throws -> T) async throws -> T {
        try await beginRead(of: wallet, isOneRead: false)
        defer { endRead() }
        return try await edit()
    }

    /// Those whose start isn't noted yet.
    private func unstarted(_ allowances: [AllowanceView]) throws -> [AllowanceView] {
        let state = try lock.withLock { try file.load() }
        return allowances.filter { Self.isNew($0, in: state) }
    }

    private static func isNew(_ allowance: AllowanceView, in state: PaykitAutomaticPaymentState) -> Bool {
        state.startedAtMs[allowance.record.hex] == nil || start(of: allowance, in: state) == nil
    }

    /// The records, in hex, of those with a contact of whom a message waits to be judged, or may. It can be a request from before the
    /// start that looks newer, as the contact's clock can be ahead. So each counts as stopped until none waits, also after a restart,
    /// and what the contact asks for until then is the user's to pay. An Allowance that pays already isn't asked about: Paykit pays
    /// nothing by itself while a message waits. Throws, deciding nothing, once the wallet closes or iOS took its store.
    private func awaitingMessages(
        _ allowances: [AllowanceView], of wallet: PaykitAutomaticPaymentsWallet, startsAllAnew: Bool = false
    ) async throws -> Set<String> {
        var records: Set<String> = []
        for allowance in allowances {
            let waits = try await mayWait(from: allowance.counterparty, wallet)
            guard waits || startsAllAnew else { continue }
            var isNew = false
            try mutateState { isNew = $0.stoppedAllowances.insert(allowance.record.hex).inserted }
            if isNew {
                // Until now it covered what they asked for since its acceptance.
                Self.notifyHandedBack()
            }
            if waits {
                records.insert(allowance.record.hex)
            }
        }
        return records
    }

    /// Whether a message of the contact with this identity waits to be judged, or that can't be told. Throws once the wallet closes or
    /// iOS took its store.
    private func mayWait(from peer: Data, _ wallet: PaykitAutomaticPaymentsWallet) async throws -> Bool {
        do {
            return try await wallet.hasUnjudgedMessageFrom(counterparty: peer)
        } catch WalletError.Closed {
            throw WalletError.Closed
        } catch where !Task.isCancelled && !isStoreLost() {
            Logger.warn("Not known whether a contact's message waits: \(PaykitWalletService.describe(error))", context: Self.context)
            return true
        }
    }

    /// Since when `allowance` pays, nil for one that can only start anew. For a new one the contact accepted that is its acceptance, as
    /// in 3.2, unless it had to wait: with the app closed, a request made after it can arrive in the same read. One the user accepted has
    /// the time of this phone's clock, so what its contact asked for before, by a clock that is ahead, could look newer.
    private static func start(of allowance: AllowanceView, in state: PaykitAutomaticPaymentState) -> UInt64? {
        let record = allowance.record.hex
        let acceptedAtMs = allowance.proposedHere ? allowance.acceptanceCreatedAtMs : nil
        guard !state.stoppedAllowances.contains(record), let start = state.startedAtMs[record] ?? acceptedAtMs else { return nil }
        // The acceptance has the time of the contact's clock, also once it was noted as the start.
        let aheadMs = start == allowance.acceptanceCreatedAtMs ? clockToleranceMs : 0
        if let goneAtMs = state.goneAtMs?[allowance.counterparty.hex], start <= goneAtMs + aheadMs {
            return nil
        }
        return max(start, state.enabledAtMs)
    }

    /// Whether `request` was made since `allowance` pays, by the clock of the contact who made it, and wasn't there before.
    private static func covers(_ allowance: AllowanceView, _ request: OneTimeRequest, in state: PaykitAutomaticPaymentState) -> Bool {
        guard allowance.counterparty == request.id.payee, state.coveredBefore?[request.id.key]?.contains(allowance.record.hex) != false,
              let start = start(of: allowance, in: state)
        else { return false }
        return request.createdAtMs >= start
    }

    private func candidates(_ requests: [OneTimeRequest], allowances: [AllowanceView]) throws -> [Candidate] {
        guard !allowances.isEmpty else { return [] }
        let (state, handedBackKeys, leftKeys) = try lock.withLock { try (file.load(), handedBack, leftForGood) }
        let records = Set(allowances.map(\.record.hex))
        // None of these is tried again.
        let attempted = try attempted()
        return requests.compactMap { request in
            let covering = allowances.filter { Self.covers($0, request, in: state) }
            guard !covering.isEmpty, request.status == .open,
                  !state.manualRequests.contains(request.id.key), !leftKeys.contains(request.id.key),
                  handedBackKeys[request.id.key] != records,
                  !attempted.contains(PaykitIncomingRequest.ID(request: request.id).journalKey),
                  let sats = PaykitBitcoin.sats(request.amount), sats > 0
            else { return nil }
            guard request.held == nil, !request.manualOnly else {
                tellLeft(request)
                return nil
            }
            return Candidate(request: request, sats: sats, allowances: covering.filter { Self.fits(sats, $0) }, paying: records)
        }
    }

    /// Whether one payment under `allowance` can be of `sats`.
    private static func fits(_ sats: UInt64, _ allowance: AllowanceView) -> Bool {
        allowance.terms.flatMap(PaykitAllowance.bitkitLimits).map { sats <= min($0.perPayment, $0.monthly) } == true
    }

    private func tellLeft(_ request: OneTimeRequest) {
        let reason = request.held.map { "held, code=\($0.code)" } ?? "manual only"
        guard lock.withLock({ toldLeft.insert("\(request.id.key) \(reason)").inserted }) else { return }
        Logger.info("A covered request stays the user's to pay: \(reason)", context: Self.context)
    }

    /// The Allowances this wallet pays under, without those of a contact the user deleted or blocked, those another app of the
    /// identity pays under, those the user ended and those whose payments can't resume. None while they are off.
    private func payingAllowances(_ wallet: PaykitAutomaticPaymentsWallet) async throws -> Paying {
        let (paying, failure) = try await payingAndFailure(wallet)
        if let failure {
            throw failure
        }
        return paying
    }

    /// `payingAllowances`, and why the wallet couldn't tell of one of the contacts. The others are asked all the same, as they can be gone.
    private func payingAndFailure(_ wallet: PaykitAutomaticPaymentsWallet) async throws -> (paying: Paying, failure: Error?) {
        var paying = Paying()
        var failure: Error?
        let isEnabled = isEnabled()
        let appId = try await wallet.appId()
        let list = try await Self.list(wallet)
        (paying.isWhole, paying.hasAllThatOpen) = (list.leftOut == 0, list.hasAllThatOpen)
        paying.listed = Set(list.entries.map(\.record.hex))
        paying.contacts = Set(list.entries.filter(Self.mayStillPay).map(\.counterparty))
        let (known, state) = try lock.withLock {
            try (lastAllowances.records(list.entries, isWhole: list.isWhole, of: wallet as AnyObject), file.load())
        }
        for allowance in known {
            if isEnabled, Self.mayStillPay(allowance), !Self.isProposal(allowance), allowance.isExecuted(by: appId),
               !isNotResumed(allowance.record)
            {
                paying.mayYetPay.append(allowance)
            }
            let mayPay = isEnabled && Self.pays(allowance) && !isNotResumed(allowance.record) && allowance.isExecuted(by: appId)
                && state.endingAllowances?.contains(allowance.record.hex) != true
            let isChecked = allowance.role == .allower && allowance.status == .awaitingConflictCheck && allowance.acceptanceCreatedAtMs != nil
            // Also for one that pays nothing here: Paykit can leave out another one of theirs.
            var isContact: Bool?
            if Self.mayStillPay(allowance) {
                do {
                    isContact = try await self.isContact(allowance.counterparty, wallet)
                } catch WalletError.Closed {
                    // Nothing is noted for a wallet that closed, as for a wipe.
                    throw WalletError.Closed
                } catch {
                    failure = failure ?? error
                    continue
                }
            }
            if isContact == false {
                paying.notKept[allowance.counterparty, default: []].insert(allowance.record.hex)
            }
            guard mayPay, isContact != false else {
                if Self.wasAccepted(allowance) || isContact == false {
                    paying.stopped.insert(allowance.record.hex)
                } else if isChecked {
                    paying.checked.append(allowance)
                }
                continue
            }
            if isContact == nil {
                paying.unclear.insert(allowance.counterparty)
                paying.leftOut.append(allowance)
            } else if paying.listed.contains(allowance.record.hex) {
                paying.allowances.append(allowance)
            } else {
                paying.leftOut.append(allowance)
            }
        }
        lock.withLock { paidContacts = Set(paying.allowances.map(\.counterparty)) }
        return (paying, failure)
    }

    /// `payingAllowances` for a look or a pass, which writes down who turned out to be gone: they can be back before the next one, and the
    /// wallet can leave out some of their Allowances now. Once for as long as they are gone, and again for each new Allowance of theirs.
    /// Throws when that can't be kept, and, once it is, when the wallet couldn't tell of another contact.
    private func allowancesNotingGone(_ wallet: PaykitAutomaticPaymentsWallet) async throws -> Paying {
        let (paying, failure) = try await payingAndFailure(wallet)
        try lock.withLock {
            let stopped = try file.load().stoppedAllowances
            unnotedRemovals.formUnion(paying.notKept.filter { !notKept.contains($0) || !$1.isSubset(of: stopped) }.keys)
            notKept = Set(paying.notKept.keys)
            if !unnotedRemovals.isEmpty {
                try writeState { $0.stoppedAllowances.formUnion(paying.notKept.values.joined()) }
            }
        }
        if let failure {
            throw failure
        }
        return paying
    }

    /// While an Allowance waits for its key, Paykit may answer nothing at all, which leaves them all out.
    private static func list(_ wallet: PaykitAutomaticPaymentsWallet) async throws -> AllowanceList {
        do {
            return try await wallet.allowances().listed()
        } catch let WalletError.RetryLater(failure) where failure.code() == "value_awaits_key" {
            return AllowanceList(entries: [], leftOut: 1, neverOpen: 0, complete: true)
        }
    }

    /// Not one that waits for its answer, or for the check of its acceptance: it starts with that acceptance.
    private static func wasAccepted(_ allowance: AllowanceView) -> Bool {
        allowance.role == .allower && ![.proposed, .awaitingConflictCheck].contains(allowance.status)
    }

    /// One that waits for its answer, also while Paykit checks it for a conflict.
    private static func isProposal(_ allowance: AllowanceView) -> Bool {
        allowance.status == .proposed || allowance.status == .awaitingConflictCheck && allowance.acceptanceCreatedAtMs == nil
    }

    /// Neither over nor one the contact pays under: this wallet pays under it, or may once it is accepted or goes on.
    private static func mayStillPay(_ allowance: AllowanceView) -> Bool {
        allowance.role != .allowee && ![.rejected, .ended, .conflicted].contains(allowance.status)
    }

    /// Active, on Bitkit's own terms, and not paused.
    private static func pays(_ allowance: AllowanceView) -> Bool {
        allowance.isPayable && !isPaused(allowance)
    }

    private static func isPaused(_ allowance: AllowanceView) -> Bool {
        allowance.blocked == true || allowance.confirmationNeeded || allowance.resumeNeeded
    }

    /// Those that pay now, and those that go on once Paykit can read them again or has checked their acceptance.
    private static func payers(_ paying: Paying, in state: PaykitAutomaticPaymentState) -> [AllowanceView] {
        paying.allowances + paying.leftOut + paying.mayYetPay.filter {
            $0.status == .awaitingConflictCheck && !isPaused($0) && state.endingAllowances?.contains($0.record.hex) != true
        }
    }

    /// Whether a payment sent now can go out: a channel that reconnected, or Spark once it is connected, covers it. A stopped
    /// node leaves its last channels listed, so it has to run, unless this wallet has none and Spark alone can pay.
    @MainActor
    static func canPayNow(_ sats: UInt64) -> Bool {
        guard LightningService.shared.status?.isRunning == true else {
            return LightningService.shared.sparkAloneCovers(amountSats: sats)
        }
        return LightningService.shared.canSendAtOnce(amountSats: sats)
    }

    /// As `canPayNow`, for an amount that counts its fee limit already. Spark's quoted fee includes its service fee, so the whole
    /// balance covers such an amount, not only what `readySendableSats` leaves after keeping that fee back.
    @MainActor
    static func canPayWithFeeNow(_ sats: UInt64) -> Bool {
        let spark = SparkManager.shared
        return canPayNow(sats) || (spark.canPayAlone && spark.balanceSats >= max(1, sats))
    }

    /// Also where the transfers can't be read. The end of each asks for `recheckPostedNotices`.
    private static var isTransferUnderWay: Bool {
        guard let transfers = try? TransferStorage.shared.getActiveTransfers() else { return true }
        return !transfers.isEmpty || LightningService.shared.sparkMovesUnderWay.withLock { $0 > 0 }
    }

    /// Whether Spending (LDK channels and Spark) is live and settled with no active transfer to Spending,
    /// unready/unusable channel, or unsettled Spark state. Fails closed whenever state is unknown or transitioning.
    @MainActor
    static func areSpendingRailsSettledNow() -> Bool {
        let spark = SparkManager.shared
        // Asked before Spark, which a transfer can leave unsettled until it ends.
        guard !isTransferUnderWay else {
            if noticeFailure.get() != nil {
                deferNotice.get()?(.transfer)
            }
            return false
        }
        if noticeFailure.get() != nil, spark.isSupported, !spark.isBalanceSettled {
            deferNotice.get()?(.spark)
            return false
        }
        if LightningService.shared.status?.isRunning == true {
            guard let channels = LightningService.shared.channels,
                  channels.allSatisfy({ $0.isChannelReady && $0.isUsable })
            else { return false }
            return !spark.isSupported || spark.isSpendingSettledForNotice
        }
        guard spark.isSupported else { return false }
        return !ScanPaymentState.mayHaveChannels(
            publishedChannels: nil, storedChannelCount: LightningService.shared.storedChannelCount()
        ) && LightningService.shared.hasCompleteLdkAttempts
            && spark.isSpendingSettledForNotice
    }

    @MainActor
    private static func spendingSettledNow() async -> Bool {
        let running = LightningService.shared.status?.isRunning == true
        guard areSpendingRailsSettledNow(),
              await LightningService.shared.spendingSendsSettled(nodeRunning: running, requireFreshChannels: true)
        else { return false }
        return running == (LightningService.shared.status?.isRunning == true) && areSpendingRailsSettledNow()
    }

    /// A shortfall requires current balances and no unsettled sends on either Spending rail.
    @MainActor
    static func isBalanceConfirmedShortNow(_ sats: UInt64) async -> Bool {
        guard await spendingSettledNow() else { return false }
        let spark = SparkManager.shared
        if LightningService.shared.status?.isRunning == true {
            guard let channels = LightningService.shared.channels,
                  !LightningService.channelsCover(amountSats: sats, channels: channels)
            else { return false }
            guard spark.isSupported else { return true }
            guard let sendable = spark.readySendableSats else { return false }
            return sendable < max(1, sats)
        }
        guard spark.isSupported, let sendable = spark.readySendableSats else { return false }
        return LightningService.shared.sparkAloneCannotPay(amountSats: sats, bolt11: nil) && sendable < max(1, sats)
    }

    private static func isLightningAllowed(_ request: OneTimeRequest) -> Bool {
        guard let endpoints = request.acceptedEndpointIdentifiers else { return true }
        return endpoints.contains(where: PaykitBitcoin.isLightning)
    }

    private static func takesBolt11(_ request: OneTimeRequest) -> Bool {
        request.acceptedEndpointIdentifiers?.contains(PaykitBitcoin.lightningBolt11) ?? true
    }

    private func isExpiredNow(_ request: OneTimeRequest) -> Bool {
        request.payableUntilMs.map { now().paykitMs >= $0 } ?? false
    }

    private func isAlreadyNotifiedInsufficient(_ key: String) -> Bool {
        lock.withLock {
            notifiedInsufficientBalance.contains(key)
                || (try? file.load().insufficientBalanceNotified?.contains(key)) == true
        }
    }

    /// Reconciliation can write the ledger on the wallet's payment queue. Reuse unchanged room only to
    /// retain an existing alert. A new UTC month, terms, totals or local attempts invalidate it.
    private struct MonthlyCheck {
        struct Evidence: Equatable {
            let month: Date?
            let paid: String
            let reserved: String
            let monthly: UInt64
            let perPayment: UInt64
            let attempts: [String: PaykitMethodAttempt.State]
        }

        let evidence: Evidence
        let remaining: UInt64
    }

    /// A missing answer cannot justify a new notice or withdrawing an existing one.
    private func hasMonthlyRoom(
        _ allowance: AllowanceView, sats: UInt64, wallet: PaykitAutomaticPaymentsWallet, epoch: Int, alreadyPosted: Bool
    ) async -> Bool? {
        guard let limits = allowance.terms.flatMap(PaykitAllowance.bitkitLimits),
              let totals = allowance.totals, let attempts = try? journal.attempts()
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        if let utc = TimeZone(secondsFromGMT: 0) {
            calendar.timeZone = utc
        }
        let evidence = MonthlyCheck.Evidence(
            month: calendar.dateInterval(of: .month, for: now())?.start,
            paid: totals.paid.value, reserved: totals.reserved.value, monthly: limits.monthly, perPayment: limits.perPayment,
            attempts: attempts.reduce(into: [:]) { states, attempt in
                if attempt.allowance == allowance.record.hex {
                    states[attempt.attemptId] = attempt.state
                }
            }
        )
        if let prior = lock.withLock({ monthlyChecks[allowance.record] }), prior.evidence == evidence,
           alreadyPosted || sats > prior.remaining
        {
            return sats <= prior.remaining
        }
        guard await canStartNoticeCall(wallet, epoch: epoch) else { return nil }
        let usage = try? await wallet.reconcileAllowance(record: allowance.record)
        // Even a lost reply can follow a durable ledger change.
        allowanceChecked()
        guard isCurrentNoticeEpoch(epoch), !Task.isCancelled, let period = usage?.periods.first,
              let used = PaykitBitcoin.satsRoundedUp(Amount(asset: PaykitBitcoin.asset, value: period.amount))
        else { return nil }
        let remaining = limits.monthly - min(used, limits.monthly)
        return lock.withLock {
            guard noticeEpoch == epoch else { return nil }
            monthlyChecks[allowance.record] = MonthlyCheck(evidence: evidence, remaining: remaining)
            return sats <= remaining
        }
    }

    /// The native queue cannot preempt a network call. Yield to payments, their proofs and the lists before starting one.
    private func canStartNoticeCall(_ wallet: PaykitAutomaticPaymentsWallet, epoch: Int) async -> Bool {
        guard await isUserHere() else { return false }
        let isAnyOpen = await openRequest() != nil
        guard !Task.isCancelled, canCheckMonthlyRoom(wallet), isCurrentNoticeEpoch(epoch) else { return false }
        guard !isAnyOpen else {
            // A refused payment isn't tried again, so only this keeps its notice.
            if Self.noticeFailure.get() != nil {
                Self.deferNotice.get()?(.sheet)
            }
            return false
        }
        guard !isAnyAwaited, !walletBusy() else {
            Self.deferNotice.get()?(.wallet)
            return false
        }
        return true
    }

    private func canCheckMonthlyRoom(_ wallet: PaykitAutomaticPaymentsWallet) -> Bool {
        isReconciled(wallet) && !isOwnKeyHeldBack() && !PaykitWalletPause.shared.stands && !isStoreLost()
    }

    private func spendingIsClear(for request: RequestId) -> Bool {
        guard let checks = try? paymentChecks(), let attempts = try? journal.attempts() else { return false }
        // A paid record may still await confirmation. Only an open check on this request or an
        // unresolved send that could move Spending can prevent a new notice.
        guard !checks.contains(where: { $0.requestHash == request.requestHash && $0.periodStart == nil }) else { return false }
        if attempts.contains(where: { $0.state == .submitting && ($0.rail == .lightning || $0.viaSpending) }) {
            return false
        }
        return !checks.contains { check in
            check.usdtTransferId == nil && !attempts.contains { $0.attemptId == check.attemptId }
        }
    }

    private static func noticeEnded(_ request: OneTimeRequest) -> Bool {
        request.receipt != nil || [.paid, .rejected, .cancelled, .expired, .blocked].contains(request.status)
    }

    /// Automatic payments allow 10 msat per sat. Spark accepts whole-sat fees up to that cap, rounded down.
    private static func feeCapSats(for sats: UInt64) -> UInt64 {
        sats / 100
    }

    private func isCurrentNoticeEpoch(_ epoch: Int) -> Bool {
        lock.withLock { noticeEpoch == epoch }
    }

    private func isEligibleForInsufficientNotice(_ request: OneTimeRequest) -> Bool {
        request.status == .open && request.receipt == nil && request.held == nil && !request.manualOnly && !isExpiredNow(request)
    }

    private func openings(of key: String) -> Int {
        lock.withLock { openings[key, default: 0] }
    }

    @discardableResult
    private func enqueueNoticeWork(
        epoch: Int, onRelease: Bool = false,
        _ work: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never>? {
        // A cancelled payment can release the wallet. Only the notice epoch owns the new turn.
        guard onRelease || !Task.isCancelled else { return nil }
        return lock.withLock { () -> Task<Void, Never>? in
            guard noticeEpoch == epoch else { return nil }
            noticeGeneration += 1
            let generation = noticeGeneration
            let previous = noticeTask
            let next = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                defer {
                    lock.withLock {
                        self.noticeWork[generation] = nil
                        if self.noticeGeneration == generation {
                            self.noticeTask = nil
                        }
                    }
                    // An idle event can precede registration or arrive during this check.
                    self.resumeDeferredNotices()
                }
                guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
                await work()
            }
            noticeWork[generation] = next
            noticeTask = next
            return next
        }
    }

    private func scheduleInsufficientBalanceNotices(wallet: PaykitAutomaticPaymentsWallet, epoch: Int) {
        enqueueNoticeWork(epoch: epoch) { [weak self] in
            guard let self, !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
            await runSerializedNoticeCheck(wallet: wallet, epoch: epoch)
        }
    }

    /// Only the observed false-to-true transition can release a wait for a settled Spark balance.
    func sparkBalanceSettled() {
        lock.withLock {
            if deferredNotices?.needsSpark == true {
                deferredNotices?.needsSpark = false
            }
        }
        resumeDeferredNotices()
    }

    /// Read under the lock.
    private var isDeferredCheckDue: Bool {
        guard noticeTask == nil, let deferred = deferredNotices, deferred.ready,
              !deferred.needsTransferEnd || !Self.isTransferUnderWay
        else { return false }
        // A sheet can also go with its scene, which tells nothing.
        return !isRequestOpen || sheets == nil || keptFailures.isEmpty
    }

    /// Called after releasing the resource's lock. Multiple signals and missed checks share one queued turn.
    func resumeDeferredNotices(channelsUpdated: Bool = false) {
        let waiting = lock.withLock {
            if channelsUpdated {
                deferredNotices?.needsChannels = false
            }
            return isDeferredCheckDue
        }
        guard waiting, !isAnyAwaited, !walletBusy() else { return }
        let pending = lock.withLock { () -> DeferredNotices? in
            guard isDeferredCheckDue else { return nil }
            defer { deferredNotices = nil }
            return deferredNotices
        }
        guard let pending else { return }
        enqueueNoticeWork(epoch: pending.epoch, onRelease: true) { [weak self] in
            guard let self, let wallet = await wallet(), wallet as AnyObject === pending.wallet,
                  await isUserHere(), currentIdentity() == pending.identity, reconciliationVersion == pending.version, canCheckMonthlyRoom(wallet)
            else { return }
            await Self.deferNotice.withValue({ [weak self] reason in
                // The next pass asks about a request without a failed payment again.
                guard Self.noticeFailure.get() != nil else { return }
                self?.rememberMissedCheck(reason: reason, owner: pending.identity, wallet: wallet, version: pending.version, epoch: pending.epoch)
            }) {
                await self.evaluateNotices(wallet: wallet, epoch: pending.epoch, expectedIdentity: pending.identity)
            }
        }
    }

    private func runSerializedNoticeCheck(wallet: PaykitAutomaticPaymentsWallet, epoch: Int) async {
        let owner = currentIdentity()
        let version = reconciliationVersion
        await Self.deferNotice.withValue({ [weak self] reason in
            guard let self, let owner, !owner.isEmpty else { return }
            rememberMissedCheck(reason: reason, owner: owner, wallet: wallet, version: version, epoch: epoch)
        }) {
            await self.evaluateNotices(wallet: wallet, epoch: epoch)
        }
    }

    private func rememberMissedCheck(reason: NoticeWait, owner: String, wallet: PaykitAutomaticPaymentsWallet, version: Int, epoch: Int) {
        lock.withLock {
            guard noticeEpoch == epoch, reconciliationsAwaited == version, reconciled === wallet as AnyObject else { return }
            if deferredNotices == nil {
                deferredNotices = DeferredNotices(
                    wallet: wallet as? (any PaykitAutomaticPaymentsWallet & AnyObject), version: version, identity: owner, epoch: epoch
                )
            }
            guard deferredNotices?.identity == owner, deferredNotices?.wallet === wallet as AnyObject else { return }
            if reason == .channels {
                deferredNotices?.needsChannels = true
            }
            if reason == .spark {
                deferredNotices?.needsSpark = true
            }
            if reason == .transfer {
                deferredNotices?.needsTransferEnd = true
            }
        }
    }

    /// Takes a fresh wallet snapshot inside the serialized `noticeTask` turn so Spark-triggered and ordinary checks
    /// never race with an older empty snapshot, and rechecks `noticeEpoch` after every notification await.
    private func evaluateNotices(
        wallet: PaykitAutomaticPaymentsWallet,
        epoch: Int,
        expectedIdentity: String? = nil,
        withdrawOnly: Bool = false
    ) async {
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
        let openingsAtStart = lock.withLock { openings }
        let isNoticeAllowed = await insufficientBalanceNotifier.isAllowed()
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
        if !isEnabled() || !isNoticeAllowed {
            await removeNotices(nil, epoch: epoch)
            return
        }
        await awaited.areMade()
        if wallet is NativeWallet {
            await PaykitScreenReads.shared.areDone()
        }
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
        let canPost = !withdrawOnly && canCheckMonthlyRoom(wallet)
        if !canPost {
            guard await !insufficientBalanceNotifier.activeKeys().isEmpty,
                  let current = await self.wallet(), current as AnyObject === wallet as AnyObject
            else { return }
        }
        let open = await openRequest()
        // Before the list is read, as that says nothing of a request that came after it.
        let kept = lock.withLock { Array(keptFailures.values) }
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch),
              let requests = try? await wallet.requests(), isCurrentNoticeEpoch(epoch)
        else { return }
        let snapshot = await noticeAllowances(wallet, epoch: epoch)
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
        guard canPost, requests.complete, let paying = snapshot else {
            await clearStaleInsufficientBalance(
                wallet: wallet, epoch: epoch, requests: requests, paying: snapshot, openRequest: open, confirmedInsufficient: []
            )
            return
        }
        let eligible = requests.entries.filter(isEligibleForInsufficientNotice)
        let noticeCandidates = (try? candidates(eligible, allowances: paying.allowances)) ?? []
        var confirmedInsufficient = Set<String>()
        for candidate in noticeCandidates where candidate.request.id != open {
            guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
            if await notifyInsufficientBalance(
                candidate, wallet: wallet, epoch: epoch, isAfterFailure: false, expectedIdentity: expectedIdentity,
                openings: openingsAtStart[candidate.request.id.key, default: 0]
            ) {
                confirmedInsufficient.insert(candidate.request.id.key)
            }
        }
        for failure in failuresToTell(kept, among: requests) {
            let sats = failure.sats
            guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
            guard let fresh = requests.entries.first(where: { $0.id == failure.request }),
                  PaykitBitcoin.sats(fresh.amount) == sats,
                  let state = lock.withLock({ try? file.load() })
            else { continue }
            let covering = paying.allowances.filter {
                $0.record == failure.record && Self.covers($0, fresh, in: state) && Self.fits(sats, $0)
            }
            let candidate = Candidate(request: fresh, sats: sats, allowances: covering, paying: [])
            let confirmed = await Self.noticeFailure.withValue(failure) {
                await self.notifyInsufficientBalance(
                    candidate, wallet: wallet, epoch: epoch, isAfterFailure: true, expectedIdentity: expectedIdentity,
                    openings: failure.openings
                )
            }
            if confirmed {
                lock.withLock { keptFailures[fresh.id.key] = nil }
                confirmedInsufficient.insert(fresh.id.key)
            }
        }
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
        await clearStaleInsufficientBalance(
            wallet: wallet,
            epoch: epoch,
            requests: requests,
            paying: paying,
            openRequest: open,
            confirmedInsufficient: confirmedInsufficient
        )
    }

    /// Those of `kept` that are still kept, without those whose request is over, was seen or was told of.
    private func failuresToTell(_ kept: [InsufficientFailure], among requests: OneTimeRequestList) -> [InsufficientFailure] {
        kept.filter { failure in
            let key = failure.request.key
            guard lock.withLock({ keptFailures[key] != nil }) else { return false }
            let request = requests.entries.first { $0.id == failure.request }
            let isOver = request.map { Self.noticeEnded($0) || isExpiredNow($0) } ?? requests.isWhole
            guard isOver || openings(of: key) != failure.openings || isAlreadyNotifiedInsufficient(key) else { return true }
            lock.withLock { keptFailures[key] = nil }
            return false
        }
    }

    /// A notice must not update the payment pass's last-listed records or contact history.
    private func noticeAllowances(_ wallet: PaykitAutomaticPaymentsWallet, epoch: Int) async -> Paying? {
        guard isCurrentNoticeEpoch(epoch), let app = try? await wallet.appId(), isCurrentNoticeEpoch(epoch),
              let list = try? await Self.list(wallet)
        else { return nil }
        return lock.withLock {
            guard noticeEpoch == epoch, let state = try? file.load() else { return nil }
            var paying = Paying()
            paying.hasAllThatOpen = list.hasAllThatOpen
            paying.listed = Set(list.entries.map(\.record.hex))
            paying.allowances = list.entries.filter {
                Self.pays($0) && $0.isExecuted(by: app) && !notResumed.contains($0.record)
                    && state.endingAllowances?.contains($0.record.hex) != true
            }
            let current = Set(paying.allowances.map(\.record))
            monthlyChecks = monthlyChecks.filter { current.contains($0.key) }
            return paying
        }
    }

    private func notifyInsufficientBalance(
        _ candidate: Candidate, wallet: PaykitAutomaticPaymentsWallet, epoch: Int, isAfterFailure: Bool, expectedIdentity: String?,
        openings: Int
    ) async -> Bool {
        let request = candidate.request
        let key = request.id.key
        let requiredSats = isAfterFailure ? candidate.sats.saturatingAdd(Self.feeCapSats(for: candidate.sats)) : candidate.sats
        guard !isAlreadyNotifiedInsufficient(key), !candidate.usable.isEmpty,
              isEligibleForInsufficientNotice(request), Self.isLightningAllowed(request),
              let identity = currentIdentity(), !identity.isEmpty, expectedIdentity == nil || expectedIdentity == identity,
              await isSignedIn(),
              await openRequest() != request.id, isCurrentNoticeEpoch(epoch), spendingIsClear(for: request.id),
              await isShortfallStillConfirmed(
                  requiredSats: requiredSats, takesBolt11: Self.takesBolt11(request), epoch: epoch, isAfterFailure: isAfterFailure
              ),
              await (try? isContactForNotice(request.id.payee, wallet, epoch: epoch)) == true, isCurrentNoticeEpoch(epoch)
        else { return false }
        var covered: AllowanceView?
        for allowance in candidate.usable {
            if await hasMonthlyRoom(allowance, sats: candidate.sats, wallet: wallet, epoch: epoch, alreadyPosted: false) == true {
                covered = allowance
                break
            }
        }
        guard let covered, isCurrentNoticeEpoch(epoch) else { return false }
        let activeKeys = await insufficientBalanceNotifier.activeKeys()
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return false }
        if activeKeys.contains(key) {
            lock.withLock {
                guard noticeEpoch == epoch else { return }
                notifiedInsufficientBalance.insert(key)
                try? file.mutate { state in
                    var notified = state.insufficientBalanceNotified ?? []
                    notified.insert(key)
                    state.insufficientBalanceNotified = notified
                }
            }
            return false
        }
        guard await noticeStillValid(
            request, covered: covered, requiredSats: requiredSats, wallet: wallet, epoch: epoch, isAfterFailure: isAfterFailure
        ), currentIdentity() == identity else { return false }
        // Persist deduplication marker BEFORE posting so cancellation, failed persistence, or process death after add
        // cannot duplicate on restart. Fail closed when persistence fails.
        let persisted = lock.withLock { () -> Bool in
            guard noticeEpoch == epoch,
                  !notifiedInsufficientBalance.contains(key),
                  (try? file.load().insufficientBalanceNotified?.contains(key)) != true
            else { return false }
            do {
                try file.mutate { state in
                    var notified = state.insufficientBalanceNotified ?? []
                    notified.insert(key)
                    state.insufficientBalanceNotified = notified
                }
                notifiedInsufficientBalance.insert(key)
                return true
            } catch {
                Logger.warn("Failed to persist insufficient-balance notice key", context: Self.context)
                return false
            }
        }
        guard persisted else { return false }
        let subjectText = PaykitPushSubject.request(request.id).text
        let takesBolt11 = Self.takesBolt11(request)
        let posted = await insufficientBalanceNotifier.post(key, subjectText, identity, { [weak self] in
            guard let self else { return false }
            return isCurrentNoticeEpoch(epoch) && currentIdentity() == identity && isEnabled() && !isStoreLost()
                && !PaykitWalletPause.shared.stands && !isOwnKeyHeldBack() && self.openings(of: key) == openings
        }, { [weak self] in
            guard let self else { return false }
            let isShort = await isShortfallStillConfirmed(
                requiredSats: requiredSats, takesBolt11: takesBolt11, epoch: epoch, isAfterFailure: isAfterFailure
            )
            // It can have expired while iOS answered, or while this was asked.
            return isShort && !isExpiredNow(request)
        })
        if !posted {
            guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return false }
            let stillActive = await insufficientBalanceNotifier.activeKeys().contains(key)
            guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return false }
            if !stillActive {
                lock.withLock {
                    guard noticeEpoch == epoch else { return }
                    notifiedInsufficientBalance.remove(key)
                    try? file.mutate { state in
                        state.insufficientBalanceNotified?.remove(key)
                    }
                }
                return false
            }
        }
        // Once delivery succeeds, withdraw only for a definite change, just as on later checks.
        guard isCurrentNoticeEpoch(epoch) else { return false }
        guard isEnabled(), await insufficientBalanceNotifier.isAllowed() else {
            await removeNotices([key], epoch: epoch)
            return false
        }
        if isCurrentNoticeEpoch(epoch), let fresh = try? await wallet.request(id: request.id),
           await shouldWithdrawNotice(
               fresh, wallet: wallet, epoch: epoch, paying: noticeAllowances(wallet, epoch: epoch),
               openRequest: openRequest(), postedUnder: covered.record.hex
           )
        {
            await removeNotices([key], epoch: epoch)
            return false
        }
        return true
    }

    private func noticeStillValid(
        _ request: OneTimeRequest,
        covered: AllowanceView,
        requiredSats: UInt64,
        wallet: PaykitAutomaticPaymentsWallet,
        epoch: Int,
        isAfterFailure: Bool
    ) async -> Bool {
        guard isCurrentNoticeEpoch(epoch), isReconciled(wallet),
              await insufficientBalanceNotifier.isAllowed(), isCurrentNoticeEpoch(epoch),
              await (try? isContactForNotice(request.id.payee, wallet, epoch: epoch)) == true, isCurrentNoticeEpoch(epoch),
              let fresh = try? await wallet.request(id: request.id), isEligibleForInsufficientNotice(fresh),
              Self.isLightningAllowed(fresh), let sats = PaykitBitcoin.sats(fresh.amount), sats == PaykitBitcoin.sats(request.amount),
              let paying = await noticeAllowances(wallet, epoch: epoch),
              let allowance = paying.allowances.first(where: { $0.record == covered.record }),
              allowance.consented, let totals = allowance.totals, totals.paid.value == covered.totals?.paid.value,
              totals.reserved.value == covered.totals?.reserved.value,
              await isSignedIn(), await openRequest() != request.id,
              await isShortfallStillConfirmed(
                  requiredSats: requiredSats, takesBolt11: Self.takesBolt11(fresh), epoch: epoch, isAfterFailure: isAfterFailure
              ),
              isEnabled(), isReconciled(wallet), !isStoreLost(), !isOwnKeyHeldBack(), !PaykitWalletPause.shared.stands,
              !isLeaving(request.id.payee), spendingIsClear(for: request.id), let state = lock.withLock({ try? file.load() }),
              isAfterFailure || !state.manualRequests.contains(request.id.key),
              state.endingAllowances?.contains(allowance.record.hex) != true, !isNotResumed(allowance.record),
              Self.covers(allowance, fresh, in: state), Self.fits(sats, allowance)
        else { return false }
        return isAfterFailure || (try? attempted().contains(PaykitIncomingRequest.ID(request: request.id).journalKey)) == false
    }

    /// Only for a new notice. One that is up stays, as it isn't known to be over.
    private func isShortfallStillConfirmed(requiredSats: UInt64, takesBolt11: Bool, epoch: Int, isAfterFailure: Bool) async -> Bool {
        // A request that takes only LNURL waits for the node, so then the balance isn't what holds its payment up.
        if !takesBolt11, await !isNodeRunning() {
            return false
        }
        if isAfterFailure {
            guard await areSpendingRailsSettled() else { return false }
        }
        // Under 100 sats the fee limit is 0, so Spark's own fee has to be left beside the amount.
        let covers = isAfterFailure && Self.feeCapSats(for: requiredSats) > 0 ? canPayWithFee : canPay
        // Asked again last, as the balance can rise meanwhile and the check in between leaves out the fee limit.
        var isCovered = await covers(requiredSats)
        if !isCovered {
            guard await isBalanceConfirmedShort(requiredSats) else { return false }
            isCovered = await covers(requiredSats)
        }
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return false }
        if isCovered, let failure = Self.noticeFailure.get() {
            lock.withLock { keptFailures[failure.request.key] = nil }
        }
        return !isCovered
    }

    /// Check the epoch on the same actor that orders removals and new posts.
    @MainActor
    private func removeNotices(_ keys: Set<String>?, epoch: Int) async {
        guard isCurrentNoticeEpoch(epoch) else { return }
        if let keys {
            await insufficientBalanceNotifier.remove(keys)
        } else {
            await insufficientBalanceNotifier.removeAll()
        }
    }

    private func clearInsufficientBalance(forPeer peer: Data, epoch: Int) async {
        let prefix = "\(peer.hex):"
        let activeMatching = await insufficientBalanceNotifier.activeKeys().filter { $0.hasPrefix(prefix) }
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
        let knownMatching = lock.withLock { notifiedInsufficientBalance.filter { $0.hasPrefix(prefix) } }
        let matching = activeMatching.union(knownMatching)
        if !matching.isEmpty {
            await removeNotices(matching, epoch: epoch)
        }
    }

    private func balanceTooLowRecord(for request: OneTimeRequest) throws -> String? {
        let journalKey = PaykitIncomingRequest.ID(request: request.id).journalKey
        return try journal.attempts().first {
            $0.paysFor == journalKey && $0.allowance != nil && $0.state == .failed && $0.failureReason == PaykitWalletPaymentMethod.balanceTooLow
        }?.allowance
    }

    /// A shortfall has to be confirmed to post. A later unknown answer leaves a delivered alert alone.
    private func shouldWithdrawNotice(
        _ request: OneTimeRequest, wallet: PaykitAutomaticPaymentsWallet, epoch: Int,
        paying: Paying?, openRequest: RequestId?, postedUnder: String? = nil
    ) async -> Bool {
        guard isCurrentNoticeEpoch(epoch) else { return false }
        if request.id == openRequest || Self.noticeEnded(request) || isExpiredNow(request) {
            return true
        }
        // These cannot pay automatically. Keep the deduplication marker if the status later changes.
        if request.status == .held || request.status == .divergent {
            return true
        }
        guard request.status == .open else { return false }
        if request.manualOnly || request.held != nil || !Self.isLightningAllowed(request) {
            return true
        }
        if await (try? isContact(request.id.payee, wallet)) == false {
            return true
        }
        guard isCurrentNoticeEpoch(epoch), let sats = PaykitBitcoin.sats(request.amount), sats > 0,
              let state = lock.withLock({ try? file.load() })
        else { return false }
        let key = request.id.key
        let failed = state.manualRequests.contains(key) || lock.withLock { leftForGood.contains(key) }
        var record = postedUnder
        if failed {
            guard spendingIsClear(for: request.id) else { return false }
            do {
                guard let refused = try balanceTooLowRecord(for: request), record == nil || record == refused else { return true }
                record = refused
            } catch {
                return false
            }
        }
        let required = failed ? sats.saturatingAdd(Self.feeCapSats(for: sats)) : sats
        let covers = failed && Self.feeCapSats(for: sats) > 0 ? canPayWithFee : canPay
        if await covers(required), await areSpendingRailsSettled(), await covers(required), spendingIsClear(for: request.id) {
            return true
        }

        // An omitted record may still cover the request. An explicit loss of consent is conclusive,
        // while missing totals or unavailable usage leave the answer unknown.
        guard let paying, paying.hasAllThatOpen || record.map(paying.listed.contains) == true else { return false }
        for allowance in paying.allowances where record == nil || allowance.record.hex == record {
            guard allowance.consented, Self.covers(allowance, request, in: state), Self.fits(sats, allowance) else { continue }
            guard spendingIsClear(for: request.id) else { return false }
            if await hasMonthlyRoom(allowance, sats: sats, wallet: wallet, epoch: epoch, alreadyPosted: true) != false {
                return false
            }
        }
        return true
    }

    private func clearStaleInsufficientBalance(
        wallet: PaykitAutomaticPaymentsWallet,
        epoch: Int,
        requests: OneTimeRequestList,
        paying: Paying?,
        openRequest: RequestId?,
        confirmedInsufficient: Set<String>
    ) async {
        let active = await insufficientBalanceNotifier.activeKeys().subtracting(confirmedInsufficient)
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch), !active.isEmpty else { return }
        let isNoticeAllowed = await insufficientBalanceNotifier.isAllowed()
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
        guard isEnabled(), isNoticeAllowed else {
            await removeNotices(active, epoch: epoch)
            return
        }
        let byKey = Dictionary(uniqueKeysWithValues: requests.entries.map { ($0.id.key, $0) })
        var stale = Set<String>()
        for key in active {
            guard !Task.isCancelled, isCurrentNoticeEpoch(epoch) else { return }
            guard let request = byKey[key] else {
                if requests.isWhole {
                    stale.insert(key)
                }
                continue
            }
            if await shouldWithdrawNotice(request, wallet: wallet, epoch: epoch, paying: paying, openRequest: openRequest) {
                stale.insert(key)
            }
        }
        guard !Task.isCancelled, isCurrentNoticeEpoch(epoch), !stale.isEmpty else { return }
        await removeNotices(stale, epoch: epoch)
    }

    /// Makes the payment of `pay`. Without the node a hold or refusal can come from that alone, so the request then waits for
    /// the node: it isn't left to the user, and nothing is told. A limit reached is one with or without it, and what stops a
    /// payment before it began, as a pause or a wallet that closes, comes through unchanged.
    static func waitingWithoutNode(
        isNodeRunning: () -> Bool = { LightningService.shared.isRunning },
        isStoreLost: () -> Bool = { PaykitWalletService.isStoreLost },
        pay: () async throws -> PaykitPayResult?
    ) async throws -> PaykitPayResult? {
        let wasNodeOff = !isNodeRunning()
        do {
            let result = try await pay()
            // A node that stopped while paying counts as off too.
            guard case let .refused(code)? = result, missingNodeCodes.contains(code), wasNodeOff || !isNodeRunning(),
                  !Task.isCancelled, !isStoreLost()
            else { return result }
        } catch {
            guard let code = failureCode(error), missingNodeCodes.contains(code), wasNodeOff || !isNodeRunning(),
                  !Task.isCancelled, !isStoreLost()
            else { throw error }
            Logger.info("A payment waits for the node: \(PaykitWalletService.describe(error))", context: context)
        }
        return .refused(code: nodeOffCode)
    }

    /// What Paykit answers when only the node being off stands in the way: it holds the Allowance back, or the payment method
    /// submitted nothing, as with an endpoint it can't decide without the node.
    private static let missingNodeCodes: Set<String> = ["allowance_execution_held", "method_not_submitted"]

    private static func failureCode(_ error: Error) -> String? {
        switch error {
        case let WalletError.NotSent(failure), let WalletError.Permanent(failure), let WalletError.NeedsUser(failure),
             let WalletError.RetryLater(failure), let WalletError.Recovery(failure), let WalletError.OutcomeUnknown(failure):
            failure.code()
        default: nil
        }
    }

    static let nodeOffCode = "node_off"

    /// Whether Paykit held the Allowance for this request after an earlier read of the feed too.
    private func isStillHeld(_ id: RequestId) -> Bool {
        lock.withLock {
            guard let first = allowanceHeldAt[id.key] else {
                allowanceHeldAt[id.key] = readCount
                return false
            }
            return first < readCount
        }
    }

    private func handBack(_ candidate: Candidate, forGood: Bool) {
        lock.withLock { handedBack[candidate.request.id.key] = candidate.paying }
        if forGood {
            leaveToUser(candidate.request.id)
        }
        Self.notifyHandedBack()
    }

    private static func notifyHandedBack() {
        notifyRequestsChanged()
        handBacks.send()
    }

    /// The user declined the request, which Paykit can list as open for a while yet: no notice says it waits for funds.
    func userDeclined(_ id: RequestId) {
        lock.withLock { openings[id.key, default: 0] += 1 }
        leaveToUser(id)
    }

    /// The request is the user's to pay for good. A payment by hand says so as it begins, so whatever comes of it, none
    /// is made automatically after it.
    func leaveToUser(_ id: RequestId) {
        lock.withLock {
            leftForGood.insert(id.key)
            deferred[id.key] = nil
            due.remove(id.key)
        }
        do {
            try mutateState { $0.manualRequests.insert(id.key) }
        } catch {
            let reason = PaykitWalletService.describe(error)
            Logger.warn("A request left to the user not noted: \(reason)", context: Self.context)
        }
    }

    // MARK: Ended by the user

    /// The user ends the Allowance with this `record`. Noted before Paykit hears of it, so nothing more is paid under it, also if the
    /// app ends first.
    func noteEnd(of record: Data) {
        changeEnds("noted") { $0.endingAllowances = ($0.endingAllowances ?? []).union([record.hex]) }
    }

    /// Its end failed, and the user knows. It pays again, but only for what is asked for from then on.
    func noteEndFailed(of record: Data, wasEnding: Bool) {
        changeEnds("taken back") { state in
            // Keep a possible earlier end. Start anew even if the phone couldn't save this end before the call.
            if !wasEnding {
                state.endingAllowances?.remove(record.hex)
            }
            state.stoppedAllowances.insert(record.hex)
        }
        Self.notifyHandedBack()
    }

    /// Paykit lists it as over.
    func noteEnded(_ record: Data) {
        changeEnds("cleared") { $0.endingAllowances?.remove(record.hex) }
    }

    /// Those the user ended that Paykit may still list as open, by record in hex.
    var endingAllowances: Set<String> {
        (try? lock.withLock { try file.load() })?.endingAllowances ?? []
    }

    /// Whether the user ended the Allowance with this record, in hex, or that can't be told.
    func isEnding(_ record: String) -> Bool {
        guard let state = try? lock.withLock({ try file.load() }) else { return true }
        return state.endingAllowances?.contains(record) == true
    }

    private func changeEnds(_ what: String, _ change: (inout PaykitAutomaticPaymentState) -> Void) {
        do {
            try mutateState(change)
        } catch {
            Logger.warn("The end of an Allowance not \(what): \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    private static func notifyRequestsChanged() {
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
    }

    private func mutateState(_ change: (inout PaykitAutomaticPaymentState) -> Void) throws {
        try lock.withLock { try writeState(change) }
    }

    /// Makes the `change`, and notes who is gone though that couldn't be written down before. Called with the lock held.
    private func writeState(_ change: (inout PaykitAutomaticPaymentState) -> Void = { _ in }) throws {
        try file.mutate { state in
            change(&state)
            guard !unnotedRemovals.isEmpty else { return }
            let nowMs = now().paykitMs
            state.goneAtMs = (state.goneAtMs ?? [:]).merging(unnotedRemovals.map { ($0.hex, nowMs) }) { $1 }
        }
        unnotedRemovals.removeAll()
    }
}
