import BitkitCore
import Combine
import Foundation

struct OnchainSendRecoveryContext: Codable, Equatable {
    let inputs: [OnchainOutpoint]
    let satsPerVbyte: UInt32
    let paymentIdentity: String?
    var candidateTxids: [String]
    var candidateFeeRates: [String: UInt32]? = nil
    var candidateFeeSats: [String: UInt64]? = nil
    /// What each version of the payment that the journal built pays and spends, by its ID in lower case. Nil in an
    /// attempt made before this was kept. In one that keeps them, a version without an entry is unknown.
    var candidateAmounts: [String: UInt64]? = nil
    var candidateInputs: [String: [OnchainOutpoint]]? = nil

    func feeRate(for txid: String) -> UInt32? {
        if let rate = candidateFeeRates?[txid.lowercased()] {
            return rate > 0 ? rate : nil
        }
        return candidateTxids.first?.caseInsensitiveCompare(txid) == .orderedSame ? satsPerVbyte : nil
    }
}

/// The attempt cannot be backed up while it is being sent or its retry waits for the user. The backup is tried again.
struct OnchainSendInProgress: LocalizedError {
    var errorDescription: String? {
        t("wallet__onchain_send_unresolved")
    }
}

/// The payment proofs cannot be backed up between the end of an attempt and the cleanup of its proof. The backup is tried
/// again, less and less often, as the cleanup may take long.
struct PaymentProofsUnsettled: LocalizedError {
    var errorDescription: String? {
        t("wallet__onchain_send_unresolved")
    }
}

enum OnchainSendAttemptError: LocalizedError, CustomStringConvertible {
    case unresolved
    case blocked(OnchainSendAttempt?)
    case duplicate
    case outcomeNotSaved
    case localFollowupNotSaved
    case retryConstruction
    case retryUnavailable
    /// The wallet builds the retry only at this rate or above.
    case retryFeeTooLow(minSatsPerVByte: UInt64)
    /// The wallet did not build the retry, for a reason that has a text of its own.
    case retryNotBuilt(OnchainError)
    /// The server did not take a transaction of the payment that it was given again. Another node may have it.
    case retryRefused(reason: String)
    /// The payment sent all of its coins, so a higher fee needs a smaller amount, and its amount is fixed.
    case retryAmountFixed
    /// A smaller amount has to wait until it is known whether the wallet still finds the payment on the network.
    case retryStillChecking
    case preDispatch(Error)
    case preDispatchCleanupFailed

    var description: String {
        errorDescription ?? t("wallet__onchain_send_unresolved")
    }

    var errorDescription: String? {
        switch self {
        case .unresolved, .blocked:
            t("wallet__onchain_send_unresolved")
        case .duplicate:
            t("wallet__onchain_send_duplicate")
        case .outcomeNotSaved:
            t("wallet__onchain_outcome_save_failed")
        case .localFollowupNotSaved, .preDispatchCleanupFailed:
            t("wallet__onchain_followup_failed")
        case .retryConstruction:
            t("wallet__onchain_retry_construction")
        case .retryUnavailable, .retryFeeTooLow, .retryNotBuilt, .retryRefused, .retryAmountFixed, .retryStillChecking:
            retryRefusal?.text ?? t("wallet__onchain_retry_unavailable")
        case let .preDispatch(error):
            error.localizedDescription
        }
    }

    /// Why a retry was refused, where that has a text of its own. It never says that nothing was sent: the first copy of
    /// the payment can still go through.
    var retryRefusal: OnchainRefusal? {
        switch self {
        case let .retryFeeTooLow(minimum): OnchainRefusal(key: "wallet__send_retry_fee_minimum", minFeeRate: minimum)
        case let .retryNotBuilt(reason): reason.refusalOnRetry
        case .retryRefused: OnchainRefusal(key: "wallet__send_again_refused")
        case .retryAmountFixed: OnchainRefusal(key: "wallet__send_retry_amount_fixed")
        case .retryStillChecking: OnchainRefusal(key: "wallet__send_retry_checking")
        case let .preDispatch(error): OnchainError.of(error)?.refusalOnSendAgain
        default: nil
        }
    }
}

enum OnchainSendAbandonError: LocalizedError {
    case requestOpen
    case mayStillConfirm
    case syncUnavailable
    case releasePending

    var errorDescription: String? {
        switch self {
        case .requestOpen, .mayStillConfirm:
            t("wallet__onchain_abandon_refused")
        case .syncUnavailable:
            t("wallet__onchain_abandon_sync")
        case .releasePending:
            t("wallet__onchain_abandon_pending")
        }
    }
}

struct OnchainSendAttempt: Codable, Equatable {
    enum Status: String, Codable {
        case pending
        case accepted
        case rejected
        case unknown

        var blocksNewSend: Bool {
            self != .accepted
        }
    }

    let id: UUID
    let walletId: String
    let requestId: PaykitPaymentRequest.ID?
    let orderId: String?
    let address: String
    var amountSats: UInt64
    let isMaxAmount: Bool
    var status: Status
    var txid: String? = nil
    var rejectionReason: String? = nil
    var localFollowupComplete = false
    var followupContext: OnchainSendFollowupContext? = nil
    var transferContext: OnchainSendTransferContext? = nil
    var recoveryContext: OnchainSendRecoveryContext? = nil
    /// Set on an attempt restored from a backup, which may not hold evidence that its transaction was broadcast.
    var restoredFromBackup: Bool? = nil
    /// Set once its request was found ended, so a release cut short after its proof was removed can finish.
    var releaseApproved: Bool? = nil
    /// The transaction spending the original's coins back to the wallet, saved before it is broadcast.
    var releaseTxid: String? = nil
    /// Set with `releaseTxid` for a cancel with the coins that were left. Its request may be open and a node may still
    /// have the payment, so the attempt and its proof stay until one of the two is in a block.
    var releaseWaitsForBlock: Bool? = nil
    /// Set on a transfer from savings to the Spark deposit address, which pays no order.
    var sparkFunding: Bool? = nil
    /// What the payment's transaction pays the address, set when the payment was found as a confirmed transaction
    /// that pays another value. `amountSats` stays the amount the send was made for: a request's proof and a retry
    /// compare with that one.
    var paidAmountSats: UInt64? = nil
    /// Whether the recipient gets the asked amount or nothing. Nil in an attempt made before this was kept.
    var isAmountFixed: Bool? = nil

    var isSparkFunding: Bool {
        sparkFunding == true && requestId == nil && orderId == nil
    }

    var blocksNewSend: Bool {
        status.blocksNewSend || !localFollowupComplete
    }

    func containsCandidate(_ txid: String?) -> Bool {
        guard let txid else { return self.txid == nil }
        return self.txid?.caseInsensitiveCompare(txid) == .orderedSame ||
            recoveryContext?.candidateTxids.contains(where: { $0.caseInsensitiveCompare(txid) == .orderedSame }) == true
    }

    func storedCandidate(_ txid: String) -> String? {
        if self.txid?.caseInsensitiveCompare(txid) == .orderedSame {
            return self.txid
        }
        return recoveryContext?.candidateTxids.first { $0.caseInsensitiveCompare(txid) == .orderedSame }
    }

    var candidateTxids: Set<String> {
        Set(orderedCandidates)
    }

    /// The transactions of the payment, oldest first, each once and in lower case.
    var orderedCandidates: [String] {
        var seen = Set<String>()
        return ((recoveryContext?.candidateTxids ?? []) + [txid].compactMap { $0 }).map { $0.lowercased() }.filter { seen.insert($0).inserted }
    }

    /// The attempt as a backup record holds it, and the transaction left out of it.
    ///
    /// A payment the journal did not build, found by the wallet as the winner, has no rate and may pay another amount.
    /// No version can read such a winner in a record. The record gets the attempt as it was before that settle: its
    /// own transactions, not accepted, no paid amount. The restored app settles it again from its wallet, and a
    /// released version cannot take a payment that was too short for the request's.
    var forBackup: (attempt: OnchainSendAttempt, foundWinner: String?) {
        guard status == .accepted, let recovery = recoveryContext, let winner = txid?.lowercased() else { return (self, nil) }
        let own = recovery.candidateTxids.enumerated().filter { index, candidate in
            index == 0 || recovery.candidateFeeRates?[candidate.lowercased()] != nil
        }.map(\.element)
        guard !own.contains(where: { $0.lowercased() == winner }), let last = own.last else { return (self, nil) }
        var before = self
        before.status = .unknown
        before.txid = last
        before.paidAmountSats = nil
        before.recoveryContext?.candidateTxids = own
        let kept = Set(own.map { $0.lowercased() })
        before.recoveryContext?.candidateFeeSats = recovery.candidateFeeSats?.filter { kept.contains($0.key.lowercased()) }
        before.recoveryContext?.candidateAmounts = recovery.candidateAmounts?.filter { kept.contains($0.key) }
        before.recoveryContext?.candidateInputs = recovery.candidateInputs?.filter { kept.contains($0.key) }
        // The follow-up's fee and rate were set to the found winner's. The record carries the first transaction's, and
        // 0, the format's unknown fee, when that one is not stored. The state is unknown, so no reason of a rejection.
        before.followupContext?.feeSats = before.recoveryContext?.candidateFeeSats?[own[0].lowercased()] ?? 0
        before.followupContext?.feeRate = recovery.satsPerVbyte
        before.rejectionReason = nil
        return (before, winner)
    }

    /// What the payment pays the address: shown and stored as the payment's value. A retry of a payment of everything
    /// can pay less than was asked. A request's proof compares with `amountSats`.
    var settledAmountSats: UInt64 {
        paidAmountSats ?? txid.flatMap { amount(of: $0) } ?? amountSats
    }

    /// A request's payment found paying less than the request asked.
    var paidShort: Bool {
        requestId != nil && settledAmountSats < amountSats
    }

    /// Whether the accepted payment is proven to its request. One found paying less than the request asked is not: it
    /// finishes as an ordinary send does.
    var provesRequest: Bool {
        requestId != nil && !paidShort
    }

    /// A Paykit payment from the node wallet that the network never confirmed accepting. Once its request
    /// has ended and no candidate reached the network, it can be released instead of blocking every send.
    /// A transfer to spending that pays a Blocktank order, which Bitkit no longer buys.
    var isBlocktankFunding: Bool {
        requestId == nil && orderId != nil
    }

    /// An ordinary savings send, which may pay a Spark exit's fee funding. It is released only once that exit no longer
    /// needs it (`SparkExitFundingRelease`).
    var mayFundSparkExit: Bool {
        requestId == nil && orderId == nil && sparkFunding != true
    }

    var canBeAbandoned: Bool {
        (requestId != nil && orderId == nil || isBlocktankFunding || mayFundSparkExit) && status != .accepted && txid != nil &&
            walletId.hasPrefix("node:") && recoveryContext?.inputs.isEmpty == false
    }

    /// What the journal must hold before the coins that are left can cancel a payment of any kind. Not after a restore:
    /// another phone can have made a version that spends only the missing coin.
    var canCancelWithRemainingCoins: Bool {
        status != .accepted && txid != nil && restoredFromBackup != true && walletId.hasPrefix("node:") && !originalCoins.isEmpty
    }

    var canRetrySamePayment: Bool {
        guard status == .pending || status == .unknown || status == .rejected, let recovery = recoveryContext,
              !recovery.inputs.isEmpty, let txid, recovery.candidateTxids.contains(txid)
        else { return false }
        return requestId == nil || recovery.paymentIdentity != nil
    }
}

struct OnchainSendFollowupContext: Codable, Equatable {
    var feeSats: UInt64
    var feeRate: UInt32
    let tags: [String]
    let contact: String?
    let createdAt: UInt64
    var backupCreatedAtMillis: UInt64? = nil
    var channelId: String? = nil
}

/// A Spark funding refused before broadcast because it would send another amount, or pay a higher mining fee, than the
/// user approved, as after the balance grew. A fixed amount's fee is bound too, as its coin selection can vary.
struct SparkFundingChanged: Error {
    /// The mining fee of the refused prepared send, nil when it was unknown.
    var preparedFeeSats: UInt64?
}

/// An initial send refused before broadcast because its prepared transaction pays a higher mining fee than the user
/// reviewed, or, for a send of everything, delivers another amount. The service keeps that transaction, so the approval of this fee sends it and not
/// another one.
struct OnchainSendFeeIncreased: Error, Equatable {
    let candidateTxid: String
    let miningFeeSats: UInt64
    let recipientAmountSats: UInt64
}

/// The transaction kept for a renewed approval is gone, belongs to another payment, or spends coins the wallet no
/// longer has. Nothing was sent, and nothing is prepared in its place.
struct OnchainSendCandidateUnavailable: LocalizedError {
    var errorDescription: String? {
        t("wallet__send_fee_candidate_unavailable")
    }
}

struct OnchainSendTransferContext: Codable, Equatable {
    let clientBalanceSats: UInt64
    let txTotalSats: UInt64
    let preTransferOnchainSats: UInt64
    var originalOrderFeeSats: UInt64? = nil
}

struct OnchainSendLocalResolution {
    let attemptId: UUID
    let walletId: String
    let txid: String
    let amountSats: UInt64
    let contact: String?
    let activity: OnchainActivity
    /// A recovered transfer to the Spark deposit address, which Spark must be told about and the funding flow left.
    var isSparkFunding = false
}

protocol OnchainSendLocalFollowupHandling {
    /// Stores what the sent activity needs under the transaction's ID before it is broadcast, so that an activity made
    /// when the wallet first lists the transaction already has it.
    func stage(_ attempt: OnchainSendAttempt) async throws
    /// Removes what `stage` stored for a transaction that was not sent.
    func unstage(txid: String) async
    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity
}

extension OnchainSendLocalFollowupHandling {
    func stage(_: OnchainSendAttempt) async throws {}
    func unstage(txid _: String) async {}
}

struct OnchainSendLocalFollowup: OnchainSendLocalFollowupHandling {
    /// The winner's fee as the wallet tells it, else the fee of its activity. Nil when neither is known.
    static func walletFee(_ attempt: OnchainSendAttempt) async throws -> UInt64? {
        try await walletFee(attempt, open: { await OnchainWalletStarter.shared.openIfClosed() }) {
            try await OnchainWallets.sending.broadcastStatus(txids: [$0])
        }
    }

    /// The wallet is opened first: a send that a restore brought back is followed up before anything else opened it, and
    /// is not asked for its fee a second time.
    static func walletFee(
        _ attempt: OnchainSendAttempt, open: () async -> Void, status: (String) async throws -> OnchainBroadcastStatus
    ) async throws -> UInt64? {
        guard let txid = attempt.txid else { return nil }
        await open()
        if case let .accepted(_, fee?, _) = try? await status(txid) {
            return fee
        }
        let fee = try? await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid)?.fee
        return fee.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The fee and rate the follow-up gives the payment's activity, and whether each replaces what an existing
    /// activity holds.
    ///
    /// The first transaction's values are the ones the send was built with, and an existing activity keeps its own.
    /// For a later transaction only what is known of that transaction is written: the first one's fee and rate are
    /// not its fee and rate. What is not known is left alone on an existing activity and is zero on a new one and in
    /// the metadata stored for the transaction: the activity has no other value for an unknown fee or rate, and the
    /// wallet's event for the transaction replaces a zero.
    static func activityFees(
        _ attempt: OnchainSendAttempt, txid: String, context: OnchainSendFollowupContext
    ) -> (feeSats: UInt64, feeRate: UInt32, overwritesFee: Bool, overwritesRate: Bool) {
        guard let recovery = attempt.recoveryContext, recovery.candidateTxids.first?.caseInsensitiveCompare(txid) != .orderedSame else {
            return (context.feeSats, context.feeRate, false, false)
        }
        let fee = recovery.candidateFeeSats?[txid.lowercased()]
        let rate = recovery.feeRate(for: txid)
        return (fee ?? 0, rate ?? 0, fee != nil, rate != nil)
    }

    /// What is stored for a transaction before its activity exists. The rate is the transaction's own.
    static func metadata(_ attempt: OnchainSendAttempt, txid: String, context: OnchainSendFollowupContext) -> BitkitCore.PreActivityMetadata {
        let fees = activityFees(attempt, txid: txid, context: context)
        return BitkitCore.PreActivityMetadata(
            walletId: WalletScope.default, paymentId: txid, tags: context.tags, paymentHash: nil,
            txId: txid, address: attempt.address, isReceive: false, feeRate: UInt64(fees.feeRate),
            isTransfer: false, channelId: nil, createdAt: context.createdAt
        )
    }

    func stage(_ attempt: OnchainSendAttempt) async throws {
        guard let txid = attempt.txid, let context = attempt.followupContext else { return }
        try await CoreService.shared.activity.upsertPreActivityMetadata([Self.metadata(attempt, txid: txid, context: context)])
    }

    func unstage(txid: String) async {
        do {
            try await CoreService.shared.activity.deletePreActivityMetadata(paymentId: txid)
        } catch {
            Logger.warn("Could not remove the metadata of an unsent transaction: \(error)", context: "OnchainSendAttempt")
        }
    }

    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        guard let txid = attempt.txid, attempt.status == .accepted else { throw OnchainSendAttemptError.localFollowupNotSaved }
        let activity = CoreService.shared.activity
        if let context = attempt.followupContext {
            try await activity.upsertPreActivityMetadata([Self.metadata(attempt, txid: txid, context: context)])
            let fees = Self.activityFees(attempt, txid: txid, context: context)
            guard await activity.createSentOnchainActivityFromSendResult(
                txid: txid, address: attempt.address, amount: attempt.settledAmountSats,
                fee: fees.feeSats, feeRate: fees.feeRate, contact: context.contact,
                feeIsExact: fees.overwritesFee, feeRateIsExact: fees.overwritesRate,
                // Retrying an unacknowledged save must preserve later contact edits, including removal.
                preserveExistingContact: true
            ) else { throw OnchainSendAttemptError.localFollowupNotSaved }
        } else {
            guard let metadata = try await activity.getPreActivityMetadata(searchKey: txid),
                  metadata.paymentId.caseInsensitiveCompare(txid) == .orderedSame,
                  metadata.txId?.caseInsensitiveCompare(txid) == .orderedSame
            else { throw OnchainSendAttemptError.localFollowupNotSaved }
        }
        guard let saved = try await activity.getOnchainActivityByTxId(txid: txid),
              saved.txId.caseInsensitiveCompare(txid) == .orderedSame, saved.txType == .sent
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
        return saved
    }
}

protocol OnchainSendAttemptStoring: Sendable {
    func load() throws -> [OnchainSendAttempt]
    func save(_ attempts: [OnchainSendAttempt]) throws
}

struct OnchainSendAttemptStore: OnchainSendAttemptStoring {
    private static let backupDataChanged = PassthroughSubject<Void, Never>()
    static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        backupDataChanged.eraseToAnyPublisher()
    }

    func load() throws -> [OnchainSendAttempt] {
        guard let data = try Keychain.load(key: .onchainSendAttempts) else { return [] }
        return try JSONDecoder().decode([OnchainSendAttempt].self, from: data)
    }

    func save(_ attempts: [OnchainSendAttempt]) throws {
        try Keychain.upsert(key: .onchainSendAttempts, data: JSONEncoder().encode(attempts))
        Self.backupDataChanged.send()
    }
}

struct OnchainSendPendingContext: Hashable {
    let attemptId: UUID
    let walletId: String
    let txid: String?
    /// The sheet that shows it has just sent it. Otherwise it is an earlier payment.
    var isOwnPayment = false
}

actor OnchainSendAttemptService {
    static let shared = OnchainSendAttemptService()

    /// A release must share a coin with every version of the payment and pay more than any, so it replaces a version a
    /// node may still hold. Only the journal is read here: next to a version it cannot tell, every original coin is
    /// needed.
    static func releaseOutbids(_ prepared: PreparedOnchainSend, _ attempt: OnchainSendAttempt) -> Bool {
        guard let fee = prepared.miningFeeSats,
              attempt.conflicts(prepared.inputs, withEvery: attempt.orderedCandidates.map { attempt.inputs(of: $0) })
        else { return false }
        return fee > highestCandidateFee(attempt)
    }

    /// The most any transaction of the payment pays in fee.
    static func highestCandidateFee(_ attempt: OnchainSendAttempt) -> UInt64 {
        guard let recovery = attempt.recoveryContext else { return 0 }
        // A backup without per-candidate fees still bounds a retry's fee: it spends the same coins to the same output,
        // so it has the original's size at its own rate.
        let originalFee = attempt.followupContext?.feeSats ?? 0
        let originalRate = UInt64(max(recovery.satsPerVbyte, 1))
        let scaledFee = (recovery.candidateFeeRates?.values.max()).map { (originalFee * UInt64($0) + originalRate - 1) / originalRate } ?? 0
        return max(recovery.candidateFeeSats?.values.max() ?? 0, originalFee, scaledFee)
    }

    static func walletId(index: Int) -> String {
        "node:\(Env.networkName):\(WalletScope.default):\(index)"
    }

    private static let localResolutionSubject = PassthroughSubject<OnchainSendLocalResolution, Never>()

    nonisolated static var localResolutionPublisher: AnyPublisher<OnchainSendLocalResolution, Never> {
        localResolutionSubject.receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }

    private let localFollowup: any OnchainSendLocalFollowupHandling
    private let winningFee: (OnchainSendAttempt) async throws -> UInt64?
    private let isWalletComplete: @Sendable () async -> Bool
    /// Starts to apply the wallet's events. It has no part in the outcome.
    private let applyEvents: @Sendable () -> Void
    /// Keeps a paid Spark funding, by its transaction and amount, for Spark and the transfer banner of a later launch. The
    /// number after them is `walletGeneration` from before the activity was saved, and the last are all transactions of the
    /// payment, as another one can still confirm.
    private let keepSparkFunding: @Sendable (String, UInt64, Int, [String]) async -> Void
    private let walletGeneration: @Sendable () async -> Int
    private let publishResolution: @Sendable (OnchainSendLocalResolution) -> Void
    private let store: any OnchainSendAttemptStoring
    private var knownAttempt: OnchainSendAttempt?
    private var heldCandidate: HeldCandidate?
    private weak var stoppingWallet: AnyObject?
    private var nativeDispatchInProgress: UUID?
    /// The wallet is asked for the rate of a retry. It sends nothing, so what the user starts meanwhile waits for its end.
    private var rateLookup: Task<UInt64?, Never>?
    /// The releases whose broadcast this process entered, by ID in lower case.
    // In memory only: after a restart a prepared release is a new object that was never sent, so freeing it is right.
    private var releasesHandedOver: Set<String> = []
    private var requestFollowupInProgress: UUID?
    private var ordinaryFollowupInProgress: UUID?

    init(
        store: any OnchainSendAttemptStoring = OnchainSendAttemptStore(),
        localFollowup: any OnchainSendLocalFollowupHandling = OnchainSendLocalFollowup(),
        winningFee: @escaping (OnchainSendAttempt) async throws -> UInt64? = OnchainSendLocalFollowup.walletFee,
        isWalletComplete: @escaping @Sendable () async -> Bool = { await OnchainWallets.isComplete },
        applyEvents: @escaping @Sendable () -> Void = { Task { await OnchainWalletService.shared.drainEventsLogged() } },
        keepSparkFunding: @escaping @Sendable (String, UInt64, Int, [String]) async -> Void = {
            await SparkFundingRecovery.keep(txid: $0, amountSats: $1, generation: $2, versions: $3)
        },
        walletGeneration: @escaping @Sendable () async -> Int = { @MainActor in SparkManager.shared.walletGeneration },
        publishResolution: @escaping @Sendable (OnchainSendLocalResolution) -> Void = { OnchainSendAttemptService.localResolutionSubject.send($0) }
    ) {
        self.applyEvents = applyEvents
        self.keepSparkFunding = keepSparkFunding
        self.walletGeneration = walletGeneration
        self.publishResolution = publishResolution
        self.isWalletComplete = isWalletComplete
        self.localFollowup = localFollowup
        self.winningFee = winningFee
        self.store = store
    }

    func backupSnapshot(wallet: PaykitPaymentStateBackup.ActiveOnchainAttempt.Wallet,
                        proofs: [PendingPaykitPaymentProof]) throws -> PaykitPaymentStateBackup.ActiveOnchainAttempt?
    {
        guard nativeDispatchInProgress == nil else { throw OnchainSendInProgress() }
        guard let attempt = try currentAttempt(), attempt.blocksNewSend else { return nil }
        if attempt.status == .pending, attempt.txid == nil,
           attempt.recoveryContext?.inputs.isEmpty != false,
           attempt.recoveryContext?.candidateTxids.isEmpty != false
        {
            throw OnchainSendAttemptError.unresolved
        }
        let billingPeriod = proofs.first {
            $0.requestId == attempt.requestId && $0.identity == attempt.recoveryContext?.paymentIdentity
        }?.billingPeriod
        if let found = attempt.forBackup.foundWinner, proofs.contains(where: {
            $0.requestId == attempt.requestId && $0.identity == attempt.recoveryContext?.paymentIdentity &&
                [$0.paymentIdentifier?.lowercased(), $0.proofData?.lowercased()].contains(found)
        }) {
            // The request's proof already names a winner the journal did not build. The record of the attempt before
            // that settle would contradict it, and the proof needs no attempt to be presented: none is written.
            return nil
        }
        let wire = try PaykitPaymentStateBackup.ActiveOnchainAttempt(attempt, wallet: wallet, billingPeriod: billingPeriod)
        _ = try wire.restored(wallet: wallet, proofs: proofs)
        return wire
    }

    func restoreBackup(_ attempt: OnchainSendAttempt?) throws {
        guard nativeDispatchInProgress == nil else { throw OnchainSendAttemptError.unresolved }
        if var previous = try currentAttempt(), previous.blocksNewSend {
            // A restore must not erase a newer unresolved candidate or another original operation.
            guard var incoming = attempt else { throw OnchainSendAttemptError.unresolved }
            // Exact fee evidence is local and absent from the shared backup record.
            previous.recoveryContext?.candidateFeeSats = nil
            incoming.recoveryContext?.candidateFeeSats = nil
            previous.restoredFromBackup = nil
            // A released version writes the attempt back without these, so they do not tell two operations apart.
            previous.forgetVersionDetails()
            incoming.forgetVersionDetails()
            // A local release approval and its transaction are not part of the shared backup record.
            previous.releaseApproved = nil
            previous.releaseTxid = nil
            previous.releaseWaitsForBlock = nil
            // The backup stamps its own follow-up time, which the live attempt never stores.
            previous.followupContext?.backupCreatedAtMillis = nil
            incoming.followupContext?.backupCreatedAtMillis = nil
            guard previous == incoming else { throw OnchainSendAttemptError.unresolved }
            return
        }
        var restored = attempt
        restored?.restoredFromBackup = true
        try store.save(restored.map { [$0] } ?? [])
        knownAttempt = restored
    }

    /// A prepared transaction refused for its higher fee, with the payment it was prepared for.
    private struct HeldCandidate {
        let prepared: PreparedOnchainSend
        let payment: Payment
        /// The wallet that prepared it, the only one that can send it.
        let wallet: AnyObject?

        struct Payment: Equatable {
            let walletIndex: Int
            let address: String
            let amountSats: UInt64
            let satsPerVbyte: UInt32
            let inputs: Set<OnchainOutpoint>?
            let isMaxAmount: Bool
            let requestId: PaykitPaymentRequest.ID?
            let paymentIdentity: String?
            let paymentDeadline: PaykitPreciseInstant?
        }
    }

    /// A send, a retry or a cancel returned. The events come after the journal is free, which they settle.
    private func dispatchEnded() {
        nativeDispatchInProgress = nil
        applyEvents()
    }

    /// Drops the transaction kept for a renewed approval and frees its coins, as when its send flow is left or its
    /// wallet stops. With a `txid`, only that transaction is dropped.
    func discardHeldCandidate(txid: String? = nil) async {
        guard let held = heldCandidate, txid == nil || held.prepared.txid == txid else { return }
        heldCandidate = nil
        await held.prepared.release()
    }

    /// Dropping a kept transaction persists through the wallet that prepared it, so it is dropped before that wallet
    /// stops, and a send still preparing on that wallet keeps nothing afterwards.
    private func walletStopping(_ wallet: AnyObject?) async {
        stoppingWallet = wallet
        await discardHeldCandidate()
    }

    /// - Parameters:
    ///   - reviewedMiningFeeSats: The mining fee the user approved. A prepared transaction paying more is kept and
    ///     refused with `OnchainSendFeeIncreased` before any broadcast side effect, as is a send of everything that would
    ///     deliver another amount than `amountSats`.
    ///   - reapprovedCandidateTxid: The kept transaction the user approved at its actual fee. Only that transaction is
    ///     sent; when it cannot be, the send fails with `OnchainSendCandidateUnavailable`.
    func send(
        using wallet: any OnchainSendWallet,
        address: String,
        amountSats: UInt64,
        satsPerVbyte: UInt32,
        utxosToSpend: [OnchainOutpoint]?,
        isMaxAmount: Bool,
        requestId: PaykitPaymentRequest.ID? = nil,
        orderId: String? = nil,
        paymentIdentity: String? = nil,
        followupContext: OnchainSendFollowupContext? = nil,
        transferContext: OnchainSendTransferContext? = nil,
        isSparkFunding: Bool = false,
        approvedMiningFeeSats: UInt64? = nil,
        reviewedMiningFeeSats: UInt64? = nil,
        reapprovedCandidateTxid: String? = nil,
        paymentDeadline: PaykitPreciseInstant? = nil,
        beforeBroadcastAttempt: () async throws -> Void = {},
        onPreDispatchFailure: (Error) async throws -> Void = { _ in throw OnchainSendAttemptError.preDispatchCleanupFailed },
        approvePrepared: (PreparedOnchainSend) async throws -> Void = { _ in }
    ) async throws -> OnchainSendOutcome {
        guard nativeDispatchInProgress == nil else { throw OnchainSendAttemptError.blocked(try? currentAttempt()) }
        let walletIndex = wallet.currentWalletIndex
        let sendingWallet = wallet.sendingWallet
        // Every send either sends the kept transaction or drops it, so it never outlives a later spend of its coins.
        let held = heldCandidate
        heldCandidate = nil
        if let held, held.prepared.txid != reapprovedCandidateTxid {
            await held.prepared.release()
        }
        guard nativeDispatchInProgress == nil else { throw OnchainSendAttemptError.blocked(try? currentAttempt()) }
        if let prior = try currentAdmissionAttempt(), prior.status == .accepted, let txid = prior.txid,
           prior.walletId == Self.walletId(index: walletIndex),
           prior.recoveryContext?.paymentIdentity == nil || prior.recoveryContext?.paymentIdentity == paymentIdentity,
           (requestId != nil && prior.requestId == requestId) || (orderId != nil && prior.orderId == orderId)
        {
            await held?.prepared.release()
            return .accepted(txid: txid)
        }
        let payment = HeldCandidate.Payment(
            walletIndex: walletIndex, address: address, amountSats: amountSats, satsPerVbyte: satsPerVbyte,
            inputs: utxosToSpend.map { Set($0) },
            isMaxAmount: isMaxAmount, requestId: requestId, paymentIdentity: paymentIdentity, paymentDeadline: paymentDeadline
        )
        var reapproved: PreparedOnchainSend?
        if let reapprovedCandidateTxid {
            // Checked before admission, so a transaction that cannot be sent leaves no attempt and starts no request payment.
            guard let held, held.prepared.txid == reapprovedCandidateTxid, held.payment == payment, held.wallet === sendingWallet,
                  (try? PaykitPaymentRequest.checkPaymentDeadline(paymentDeadline)) != nil
            else {
                await held?.prepared.release()
                throw OnchainSendAttemptError.preDispatch(OnchainSendCandidateUnavailable())
            }
            reapproved = held.prepared
        }
        if reviewedMiningFeeSats != nil {
            wallet.beforeWalletStops { [weak self, weak sendingWallet] in await self?.walletStopping(sendingWallet) }
        }
        let attemptId: UUID
        do {
            attemptId = try beforeAdmission {
                try admit(
                    walletId: Self.walletId(index: walletIndex),
                    requestId: requestId,
                    orderId: orderId,
                    address: address,
                    amountSats: amountSats,
                    isMaxAmount: isMaxAmount,
                    followupContext: followupContext,
                    transferContext: transferContext,
                    isSparkFunding: isSparkFunding
                )
            }
        } catch {
            await reapproved?.release()
            throw error
        }
        nativeDispatchInProgress = attemptId
        defer { dispatchEnded() }
        var prepared: PreparedOnchainSend?
        var stagedTxid: String?
        do {
            if let reapproved {
                // The approved transaction is sent as it is, or not at all.
                prepared = reapproved
                try checkWallet(wallet, index: walletIndex, sendingWallet: sendingWallet)
            } else if isMaxAmount {
                prepared = try await wallet.prepareSendAll(
                    address: address, satsPerVByte: UInt64(satsPerVbyte), utxos: utxosToSpend, deadline: paymentDeadline
                )
            } else {
                prepared = try await wallet.prepareSend(
                    address: address, amountSats: amountSats, satsPerVByte: UInt64(satsPerVbyte), utxos: utxosToSpend,
                    deadline: paymentDeadline
                )
            }
            guard let prepared else { throw OnchainSendAttemptError.unresolved }
            // The wallet that prepared must be the one this send began with: no other can send the transaction.
            try checkWallet(wallet, index: walletIndex, sendingWallet: sendingWallet)
            do {
                try validateReceipt(prepared, amount: isMaxAmount && requestId == nil ? nil : amountSats,
                                    inputs: isMaxAmount ? nil : utxosToSpend)
                guard var attempt = try currentAttempt(), attempt.id == attemptId else { throw OnchainSendAttemptError.unresolved }
                if orderId != nil && isMaxAmount {
                    guard let context = attempt.transferContext,
                          let originalFee = context.originalOrderFeeSats,
                          let miningFee = prepared.miningFeeSats,
                          miningFee <= context.txTotalSats,
                          prepared.recipientAmountSats >= originalFee,
                          prepared.recipientAmountSats <= context.txTotalSats - miningFee
                    else { throw OnchainSendAttemptError.unresolved }
                }
                // Savings never pay more than the Total the user confirmed, so a higher fee asks for another swipe.
                if isSparkFunding || approvedMiningFeeSats != nil {
                    guard prepared.recipientAmountSats == amountSats, let miningFee = prepared.miningFeeSats,
                          let approvedFee = approvedMiningFeeSats ?? followupContext?.feeSats, miningFee <= approvedFee
                    else { throw SparkFundingChanged(preparedFeeSats: prepared.miningFeeSats) }
                }
                if let reviewedMiningFeeSats {
                    guard let miningFee = prepared.miningFeeSats else { throw OnchainSendAttemptError.unresolved }
                    // The user approved one transaction by its numbers: a held one is sent as it is.
                    let isOtherAmount = reapproved == nil && isMaxAmount && prepared.recipientAmountSats != amountSats
                    if miningFee > reviewedMiningFeeSats || isOtherAmount {
                        // A wallet that began stopping while this was prepared can no longer send it.
                        guard wallet.sendingWallet === sendingWallet, stoppingWallet !== sendingWallet else {
                            throw OnchainSendCandidateUnavailable()
                        }
                        heldCandidate = HeldCandidate(prepared: prepared, payment: payment, wallet: sendingWallet)
                        throw OnchainSendFeeIncreased(
                            candidateTxid: prepared.txid, miningFeeSats: miningFee, recipientAmountSats: prepared.recipientAmountSats
                        )
                    }
                }
                attempt.amountSats = prepared.recipientAmountSats
                attempt.txid = prepared.txid
                if let miningFee = prepared.miningFeeSats {
                    attempt.followupContext?.feeSats = miningFee
                }
                attempt.recoveryContext = OnchainSendRecoveryContext(
                    inputs: prepared.inputs, satsPerVbyte: satsPerVbyte, paymentIdentity: paymentIdentity,
                    candidateTxids: [prepared.txid], candidateFeeRates: [prepared.txid.lowercased(): satsPerVbyte],
                    candidateFeeSats: prepared.miningFeeSats.map { [prepared.txid.lowercased(): $0] },
                    candidateAmounts: [prepared.txid.lowercased(): prepared.recipientAmountSats],
                    candidateInputs: [prepared.txid.lowercased(): prepared.inputs]
                )
                try store.save([attempt])
                knownAttempt = attempt
                stagedTxid = prepared.txid
                try await localFollowup.stage(attempt)
            }
            try await approvePrepared(prepared)
            try await beforeBroadcastAttempt()
            try checkWallet(wallet, index: walletIndex, sendingWallet: sendingWallet)
        } catch {
            // Nothing was handed to the wallet for sending: free the coins, unless the transaction is kept for a
            // renewed approval.
            if let prepared, heldCandidate?.prepared.txid != prepared.txid {
                await prepared.release()
            }
            if let stagedTxid {
                await localFollowup.unstage(txid: stagedTxid)
            }
            if case OnchainSendAttemptError.preDispatchCleanupFailed = error {
                throw OnchainSendAttemptError.unresolved
            }
            let preDispatchError = error
            do { try clearBeforeDispatch(attemptId: attemptId) }
            catch { throw OnchainSendAttemptError.unresolved }
            throw OnchainSendAttemptError.preDispatch(preDispatchError)
        }
        guard let prepared else { throw OnchainSendAttemptError.unresolved }

        // Nothing of this call is out yet: an exit here frees the coins. A winner with this very ID is the
        // transaction itself, which is then left alone.
        let earlier: OnchainSendOutcome?
        do {
            earlier = try winningResult(attemptId: attemptId)
        } catch {
            await prepared.release()
            throw error
        }
        if let earlier {
            if case let .accepted(txid) = earlier, txid.caseInsensitiveCompare(prepared.txid) != .orderedSame {
                await prepared.release()
                await localFollowup.unstage(txid: prepared.txid)
            }
            return earlier
        }
        let result: OnchainSendOutcome
        // Only `PreparedOnchainSendNotSubmitted` says that nothing was sent. After any other error the transaction may
        // be out: never release its receipt.
        do { result = try await normalized(prepared.broadcast(), candidate: prepared.txid) }
        catch let failure as PreparedOnchainSendNotSubmitted {
            await prepared.release()
            await localFollowup.unstage(txid: prepared.txid)
            // Remove the exact durable proof before releasing its matching wallet guard.
            do {
                if requestId != nil {
                    try await onPreDispatchFailure(failure.underlying)
                }
                try clearBeforeDispatch(attemptId: attemptId)
            } catch {
                throw OnchainSendAttemptError.unresolved
            }
            throw OnchainSendAttemptError.preDispatch(failure.underlying)
        } catch { result = .unknown(txid: prepared.txid) }

        do {
            try record(result, attemptId: attemptId)
        } catch {
            Logger.warn("Could not persist the known on-chain outcome; the durable attempt still blocks another send", context: "OnchainSendAttempt")
        }
        if case .unknown = result {
            // What the wallet learned while the broadcast was under way was not written then: read it once now.
            _ = try? await settleNow(using: wallet, flight: attemptId)
        }
        return (try? winningResult(attemptId: attemptId)) ?? result
    }

    /// The lowest whole rate in sat/vB the wallet names when it refuses a retry of `attempt` at `satsPerVbyte` for paying
    /// too little, else nil. Only the wallet knows it: it counts the fee and the size of every version, so 1 sat/vB more
    /// than the last rate can be too little. The retry is built to ask and freed again; nothing is written or sent. Nil as
    /// well while another call works on the attempt.
    func namedRetryFeeRate(
        using sender: any OnchainSendWallet, attempt: OnchainSendAttempt, satsPerVbyte: UInt32, mayPayLess: Bool
    ) async -> UInt64? {
        guard nativeDispatchInProgress == nil, let current = try? currentAttempt(), current.id == attempt.id, current.canRetrySamePayment,
              current.walletId == Self.walletId(index: sender.currentWalletIndex)
        else { return nil }
        nativeDispatchInProgress = current.id
        var asked = current
        if !mayPayLess {
            asked.isAmountFixed = true
        }
        let lookup = Task { [asked] in
            defer {
                rateLookup = nil
                dispatchEnded()
            }
            return await Self.namedFeeRate(using: sender, asked: asked, satsPerVbyte: satsPerVbyte)
        }
        rateLookup = lookup
        return await lookup.value
    }

    /// Waits until the wallet is no longer asked for the rate of a retry and has freed the coins of what it built.
    func waitForRateLookup() async {
        _ = await rateLookup?.value
    }

    private static func namedFeeRate(using sender: any OnchainSendWallet, asked: OnchainSendAttempt, satsPerVbyte: UInt32) async -> UInt64? {
        do {
            let prepared = try await sender.prepareRetry(asked, satsPerVByte: UInt64(satsPerVbyte), deadline: nil)
            await prepared.release()
            return nil
        } catch {
            switch OnchainError.of(error)?.kind {
            case let .replacementFeeTooLow(minimum, _), let .feeRateTooLow(minimum, _): return minimum
            default: return nil
            }
        }
    }

    /// - Parameter mayPayLess: Whether a payment of everything may pay the recipient less to afford a higher fee. The
    ///   user has to see the amount in `approvePrepared` then.
    /// - Parameter handOn: Saves the ID of a new transaction with what follows the payment, last before the broadcast.
    ///   The app always gives one. It ends by a time limit of its own: the send holds the attempt meanwhile.
    func retrySamePayment(
        using sender: any OnchainSendWallet, context: OnchainSendPendingContext, satsPerVbyte: UInt32? = nil,
        paymentDeadline: PaykitPreciseInstant? = nil, mayPayLess: Bool = false, handOn: OnchainHandOn? = nil,
        approvePrepared: (PreparedOnchainSend) async throws -> Void = { _ in },
        authorize: (OnchainSendAttempt, UInt32) async throws -> Void
    ) async throws -> OnchainSendOutcome {
        await waitForRateLookup()
        guard nativeDispatchInProgress == nil, let original = try currentAttempt(),
              original.id == context.attemptId, original.walletId == context.walletId,
              original.containsCandidate(context.txid), original.canRetrySamePayment,
              let recovery = original.recoveryContext
        else { throw OnchainSendAttemptError.unresolved }
        let index = sender.currentWalletIndex
        let node = sender.sendingWallet
        guard original.walletId == Self.walletId(index: index) else { throw OnchainSendAttemptError.unresolved }
        nativeDispatchInProgress = original.id
        defer { dispatchEnded() }
        let authorizedFeeRate = satsPerVbyte ?? recovery.satsPerVbyte
        guard authorizedFeeRate > 0, authorizedFeeRate <= 999 else { throw OnchainSendAttemptError.unresolved }
        try checkWallet(sender, index: index, sendingWallet: node)
        if let winner = try winningResult(attemptId: original.id) {
            return winner
        }
        // The wallet reads from the attempt whether its amount is fixed
        var asked = original
        if !mayPayLess {
            asked.isAmountFixed = true
        }
        var prepared: PreparedOnchainSend
        do {
            prepared = try await sender.prepareRetry(asked, satsPerVByte: UInt64(authorizedFeeRate), deadline: paymentDeadline)
        } catch let error as OnchainSendAttemptError {
            throw error
        } catch {
            let reason = OnchainError.of(error)
            switch reason?.kind {
            case .insufficientFunds, .cannotBuild, .useCpfp, .nothingForFee, .amountBelowDust:
                throw OnchainSendAttemptError.retryConstruction
            case .coinsChanged, .coinsSpent:
                // A coin of the payment is gone: one of its transactions, or another that pays it, may have confirmed.
                if await (try? settleNow(using: sender, flight: original.id)) != nil, let winner = try winningResult(attemptId: original.id) {
                    return winner
                }
                throw OnchainSendAttemptError.retryConstruction
            case let .replacementFeeTooLow(minSatsPerVByte, _):
                throw OnchainSendAttemptError.retryFeeTooLow(minSatsPerVByte: minSatsPerVByte)
            case .feeRateTooLow, .unsettledPayment, .droppedPayment, .parentDropped, .tooManyUnconfirmed, .mayFundChannel, .coinsNotWorthFee:
                throw reason.map(OnchainSendAttemptError.retryNotBuilt) ?? .retryUnavailable
            default:
                throw OnchainSendAttemptError.retryUnavailable
            }
        }
        // From here to the broadcast, every exit frees the coins of the prepared transaction.
        var attempt: OnchainSendAttempt
        do {
            do {
                try validateReceipt(prepared, amount: nil, inputs: nil)
                guard asked.canRetry(with: prepared) else { throw OnchainSendAttemptError.unresolved }
            } catch { throw OnchainSendAttemptError.retryConstruction }
            prepared.insteadOfSats = original.newestAmountSats.flatMap { $0 == prepared.recipientAmountSats ? nil : $0 }
            prepared.isAmountUnchecked = original.newestAmountSats == nil
            try checkWallet(sender, index: index, sendingWallet: node)
            if let winner = try winningResult(attemptId: original.id) {
                await prepared.release()
                return winner
            }
            guard let current = try currentAttempt(), current.id == original.id, current.recoveryContext == recovery
            else { throw OnchainSendAttemptError.unresolved }
            attempt = current
        } catch {
            await prepared.release()
            throw error
        }
        let addedCandidate = !attempt.containsCandidate(prepared.txid)
        if addedCandidate {
            attempt.keepVersion(prepared)
            attempt.recoveryContext?.candidateTxids.append(prepared.txid)
        }
        if let previousRate = attempt.recoveryContext?.candidateFeeRates?[prepared.txid.lowercased()],
           previousRate != authorizedFeeRate
        {
            await prepared.release()
            throw OnchainSendAttemptError.unresolved
        }
        if attempt.recoveryContext?.candidateFeeRates == nil {
            attempt.recoveryContext?.candidateFeeRates = [:]
            if let originalTxid = recovery.candidateTxids.first {
                attempt.recoveryContext?.candidateFeeRates?[originalTxid.lowercased()] = recovery.satsPerVbyte
            }
        }
        attempt.recoveryContext?.candidateFeeRates?[prepared.txid.lowercased()] = authorizedFeeRate
        if let fee = prepared.miningFeeSats {
            if let retained = attempt.recoveryContext?.candidateFeeSats?[prepared.txid.lowercased()], retained != fee {
                await prepared.release()
                throw OnchainSendAttemptError.unresolved
            }
            if attempt.recoveryContext?.candidateFeeSats == nil {
                attempt.recoveryContext?.candidateFeeSats = [:]
            }
            attempt.recoveryContext?.candidateFeeSats?[prepared.txid.lowercased()] = fee
        }
        // Keep the original rejected/unknown state until a real new outcome arrives.
        // A crash here still recognizes both possible payments and cannot unlock the wallet.
        do {
            try store.save([attempt])
        } catch {
            await prepared.release()
            throw error
        }
        knownAttempt = attempt
        // One authorization, after preparation and immediately before native dispatch.
        // It validates the original payer/request/order and the chosen fee policy without
        // repeating initial proof-start/consume side effects.
        var handedOn = OnchainHandedOn()
        do {
            try Task.checkCancellation()
            try await approvePrepared(prepared)
            try Task.checkCancellation()
            try await authorize(attempt, authorizedFeeRate)
            try Task.checkCancellation()
            try checkWallet(sender, index: index, sendingWallet: node)
            // A transaction of the payment may have confirmed while this one was prepared and approved: nothing more
            // is sent then. A wallet that cannot be read does not hold the retry back.
            _ = try? await settleNow(using: sender, flight: original.id)
            if let winner = try winningResult(attemptId: original.id) {
                await prepared.release()
                try discardUnsubmittedRetryCandidate(prepared.txid, original: original, wasAdded: addedCandidate)
                return winner
            }
            // The same transaction sent again is followed already
            if addedCandidate, let handOn {
                handedOn = try await handOn(OnchainReplacement(
                    txid: prepared.txid.lowercased(), earlierTxids: recovery.candidateTxids, address: original.address,
                    walletIndex: index, mayFundSpending: original.isSparkFunding
                ))
                do {
                    try checkWallet(sender, index: index, sendingWallet: node)
                } catch {
                    await handedOn.onNotSent()
                    throw error
                }
            }
        } catch {
            // The native dispatch closure has not been entered. Remove only the new
            // candidate from this retry; earlier submitted candidates remain guarded.
            await prepared.release()
            do { try discardUnsubmittedRetryCandidate(prepared.txid, original: original, wasAdded: addedCandidate) }
            catch { throw OnchainSendAttemptError.unresolved }
            throw error
        }
        let result: OnchainSendOutcome
        var refusal: Error?
        // Nothing of this retry was sent: only the transaction it added goes. One that was stored before stays, also
        // when it has the same ID, and so does the attempt.
        do { result = try await normalized(prepared.broadcast(), candidate: prepared.txid) }
        catch let failure as PreparedOnchainSendNotSubmitted {
            await prepared.release()
            await handedOn.tell(failure)
            do {
                try discardUnsubmittedRetryCandidate(prepared.txid, original: original, wasAdded: addedCandidate)
            } catch {
                throw OnchainSendAttemptError.unresolved
            }
            if let winner = try winningResult(attemptId: original.id) {
                return winner
            }
            throw OnchainSendAttemptError.preDispatch(failure.underlying)
        } catch {
            result = .unknown(txid: prepared.txid)
            if case OnchainSendAttemptError.retryRefused = error {
                refusal = error
            }
        }
        if case .rejected = result {
            await handedOn.onRefused()
        }
        do { try record(result, attemptId: original.id) }
        catch { Logger.warn("Could not persist the known recovery outcome; original inputs remain guarded", context: "OnchainSendAttempt") }
        if case .unknown = result {
            // What the wallet learned while the broadcast was under way was not written then: read it once now.
            _ = try? await settleNow(using: sender, flight: original.id)
        }
        if let winner = try? winningResult(attemptId: original.id) {
            return winner
        }
        if let refusal {
            throw refusal
        }
        return result
    }

    private func discardUnsubmittedRetryCandidate(_ txid: String, original: OnchainSendAttempt, wasAdded: Bool) throws {
        guard wasAdded else { return }
        guard var current = try currentAttempt(), current.id == original.id, var recovery = current.recoveryContext else {
            throw OnchainSendAttemptError.unresolved
        }
        guard current.containsCandidate(txid) else { return }
        // Never overwrite an accepted winner or remove an earlier submitted candidate.
        guard !(current.status == .accepted && current.txid?.caseInsensitiveCompare(txid) == .orderedSame),
              recovery.candidateTxids.count > 1,
              recovery.candidateTxids.first?.caseInsensitiveCompare(txid) != .orderedSame
        else { return }
        recovery.candidateTxids.removeAll { $0.caseInsensitiveCompare(txid) == .orderedSame }
        recovery.candidateFeeRates?.removeValue(forKey: txid.lowercased())
        recovery.candidateFeeSats?.removeValue(forKey: txid.lowercased())
        recovery.candidateAmounts = original.recoveryContext?.candidateAmounts
        recovery.candidateInputs = original.recoveryContext?.candidateInputs
        current.recoveryContext = recovery
        try store.save([current])
        knownAttempt = current
    }

    private func checkWallet(_ sender: any OnchainSendWallet, index: Int, sendingWallet: AnyObject?) throws {
        guard sender.currentWalletIndex == index, sender.sendingWallet === sendingWallet else {
            throw OnchainError(.notReady)
        }
    }

    private func validateReceipt(_ prepared: PreparedOnchainSend, amount: UInt64?, inputs: [OnchainOutpoint]?) throws {
        guard prepared.txid.count == 64, prepared.txid.allSatisfy(\.isHexDigit),
              prepared.recipientAmountSats > 0, amount == nil || amount == prepared.recipientAmountSats,
              !prepared.inputs.isEmpty, Set(prepared.inputs).count == prepared.inputs.count,
              prepared.inputs.allSatisfy({ $0.txid.count == 64 && $0.txid.allSatisfy(\.isHexDigit) }),
              inputs == nil || (Set(inputs ?? []) == Set(prepared.inputs) && inputs?.count == prepared.inputs.count)
        else { throw OnchainSendAttemptError.unresolved }
    }

    private func normalized(_ result: OnchainSendOutcome, candidate: String) -> OnchainSendOutcome {
        switch result {
        case let .accepted(txid) where txid == candidate: return result
        case let .rejected(txid, _) where txid == candidate: return result
        case let .unknown(txid) where txid == candidate: return result
        default: return .unknown(txid: candidate)
        }
    }

    private func winningResult(attemptId: UUID) throws -> OnchainSendOutcome? {
        guard let attempt = try currentAttempt(), attempt.id == attemptId, attempt.status == .accepted, let txid = attempt.txid
        else { return nil }
        return .accepted(txid: txid)
    }

    /// A send journal write that failed before the attempt was admitted: nothing went out, so it is a pre-dispatch
    /// failure, which callers may offer again. The journal's own refusals, and an unreadable journal, keep their meaning.
    private func beforeAdmission<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as OnchainSendAttemptError {
            throw error
        } catch {
            throw OnchainSendAttemptError.preDispatch(error)
        }
    }

    func admit(
        walletId: String,
        requestId: PaykitPaymentRequest.ID?,
        orderId: String?,
        address: String,
        amountSats: UInt64,
        isMaxAmount: Bool,
        followupContext: OnchainSendFollowupContext? = nil,
        transferContext: OnchainSendTransferContext? = nil,
        isSparkFunding: Bool = false
    ) throws -> UUID {
        guard nativeDispatchInProgress == nil else { throw OnchainSendAttemptError.blocked(try? currentAttempt()) }
        if let previous = try currentAdmissionAttempt() {
            guard !previous.blocksNewSend else {
                throw OnchainSendAttemptError.blocked(previous)
            }
            guard !(requestId != nil && previous.requestId == requestId),
                  !(orderId != nil && previous.orderId == orderId)
            else { throw OnchainSendAttemptError.duplicate }
        }
        let attempt = OnchainSendAttempt(
            id: UUID(),
            walletId: walletId,
            requestId: requestId,
            orderId: orderId,
            address: address,
            amountSats: amountSats,
            isMaxAmount: isMaxAmount,
            status: .pending,
            followupContext: followupContext,
            transferContext: transferContext,
            sparkFunding: isSparkFunding ? true : nil,
            // Only a payment of everything is not fixed: an amount from a code or a request never counts as one
            isAmountFixed: !isMaxAmount || requestId != nil || orderId != nil || isSparkFunding
        )
        try store.save([attempt])
        knownAttempt = attempt
        return attempt.id
    }

    func record(_ result: OnchainSendOutcome, attemptId: UUID) throws {
        guard var attempt = try knownAttempt ?? currentAttempt(), attempt.id == attemptId else {
            throw OnchainSendAttemptError.outcomeNotSaved
        }
        if attempt.status == .accepted {
            return
        }
        if attempt.recoveryContext == nil {
            guard attempt.status == .pending else { throw OnchainSendAttemptError.outcomeNotSaved }
        } else {
            let txid: String = switch result {
            case let .accepted(id), let .unknown(id), let .rejected(id, _): id
            }
            guard attempt.containsCandidate(txid) else { throw OnchainSendAttemptError.outcomeNotSaved }
        }
        switch result {
        case let .accepted(txid):
            attempt.status = .accepted
            attempt.txid = txid
        case let .rejected(txid, reason):
            attempt.status = .rejected
            attempt.txid = txid
            attempt.rejectionReason = reason
        case let .unknown(txid):
            attempt.status = .unknown
            attempt.txid = txid
        }
        knownAttempt = attempt
        guard try store.load().first?.id == attemptId else { throw OnchainSendAttemptError.outcomeNotSaved }
        try store.save([attempt])
    }

    /// The Spark funding still waiting on its outcome, so the confirm screen can keep the approval its swipe gave.
    func unresolvedSparkFundingAttemptId() -> UUID? {
        guard let attempt = try? currentAttempt(), attempt.isSparkFunding, attempt.status != .accepted else { return nil }
        return attempt.id
    }

    /// The journal's attempt before a new send. One that can't be read stays unresolved: it may hold an earlier send. Once
    /// read, only clearing an unsigned attempt left from before a restart can fail, a write before anything went out.
    private func currentAdmissionAttempt() throws -> OnchainSendAttempt? {
        let attempts: [OnchainSendAttempt]
        do { attempts = try store.load() } catch { throw OnchainSendAttemptError.unresolved }
        do { return try currentAttempt(in: attempts) }
        catch let error as OnchainSendAttemptError { throw error }
        catch { throw OnchainSendAttemptError.preDispatch(error) }
    }

    /// One read of the journal: the address of the send still unresolved (pending, unknown or refused, so retryable or
    /// blocking a new send; a retry always pays this same address with the same inputs), and the send a node accepted,
    /// kept after its local follow-up.
    func sendAddresses() -> (unresolved: String?, accepted: (address: String, txid: String?)?) {
        guard let attempt = try? currentAttempt() else { return (nil, nil) }
        if attempt.status.blocksNewSend {
            return (attempt.address, nil)
        }
        return (nil, attempt.status == .accepted ? (attempt.address, attempt.txid) : nil)
    }

    private func currentAttempt() throws -> OnchainSendAttempt? {
        try currentAttempt(in: store.load())
    }

    private func currentAttempt(in attempts: [OnchainSendAttempt]) throws -> OnchainSendAttempt? {
        guard attempts.count <= 1 else { throw OnchainSendAttemptError.unresolved }
        guard let saved = attempts.first else { return nil }
        if knownAttempt?.id != saved.id, nativeDispatchInProgress == nil,
           saved.status == .pending, saved.txid == nil, saved.recoveryContext == nil
        {
            try store.save([])
            return nil
        }
        return knownAttempt?.id == saved.id ? knownAttempt : saved
    }

    func acknowledgeLocalFollowup(txid: String) throws {
        guard nativeDispatchInProgress == nil else { throw OnchainSendAttemptError.unresolved }
        guard var attempt = try currentAttempt(), attempt.status == .accepted,
              attempt.txid?.caseInsensitiveCompare(txid) == .orderedSame
        else { return }
        attempt.localFollowupComplete = true
        try store.save([attempt])
        knownAttempt = attempt
    }

    func resumeAcceptedOrdinarySend(walletId: String, observedTxid: String? = nil,
                                    pendingContext: OnchainSendPendingContext? = nil) async throws -> OnchainSendLocalResolution?
    {
        guard ordinaryFollowupInProgress == nil, var attempt = try currentAttempt(), attempt.walletId == walletId,
              !attempt.provesRequest, attempt.orderId == nil, let txid = attempt.txid
        else { return nil }
        if let pendingContext {
            guard attempt.id == pendingContext.attemptId, attempt.walletId == pendingContext.walletId,
                  attempt.containsCandidate(pendingContext.txid) else { return nil }
        }
        if let observedTxid {
            guard attempt.containsCandidate(observedTxid) else { return nil }
            if attempt.status == .accepted, txid.caseInsensitiveCompare(observedTxid) != .orderedSame {
                return nil
            }
            if attempt.status != .accepted {
                attempt.status = .accepted
                attempt.txid = attempt.storedCandidate(observedTxid)
                knownAttempt = attempt
                try store.save([attempt])
            }
        }
        guard attempt.status == .accepted, nativeDispatchInProgress == nil, let txid = attempt.txid else { return nil }
        if attempt.localFollowupComplete {
            // A delayed native event must not replay metadata/contact writes or publish a new resolution.
            guard observedTxid == nil else { return nil }
            guard let saved = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid),
                  saved.txId.caseInsensitiveCompare(txid) == .orderedSame, saved.txType == .sent
            else { throw OnchainSendAttemptError.localFollowupNotSaved }
            return OnchainSendLocalResolution(
                attemptId: attempt.id, walletId: walletId, txid: txid, amountSats: saved.value, contact: saved.contact, activity: saved,
                isSparkFunding: attempt.isSparkFunding
            )
        }
        ordinaryFollowupInProgress = attempt.id
        defer { ordinaryFollowupInProgress = nil }
        var generation = 0
        if attempt.isSparkFunding {
            generation = await walletGeneration()
        }
        attempt = try await winningFollowupAttempt(attempt)
        let activity = try await localFollowup.save(attempt)
        if attempt.isSparkFunding {
            // Before the attempt is complete: nothing looks at it again after that, and the app may die before Spark is told
            await keepSparkFunding(txid, activity.value, generation, attempt.recoveryContext?.candidateTxids ?? [])
        }
        try acknowledgeLocalFollowup(txid: txid)
        let resolution = OnchainSendLocalResolution(
            attemptId: attempt.id, walletId: walletId, txid: txid, amountSats: activity.value, contact: activity.contact, activity: activity,
            isSparkFunding: attempt.isSparkFunding
        )
        publishResolution(resolution)
        return resolution
    }

    private func winningFollowupAttempt(_ original: OnchainSendAttempt) async throws -> OnchainSendAttempt {
        guard let recovery = original.recoveryContext, var context = original.followupContext,
              let txid = original.txid else { return original }
        let isOriginal = recovery.candidateTxids.first?.caseInsensitiveCompare(txid) == .orderedSame
        let retainedFee = recovery.candidateFeeSats?[txid.lowercased()] ?? (isOriginal && context.feeSats > 0 ? context.feeSats : nil)
        // A fee or a rate that nothing can tell does not hold the follow-up back: the activity keeps what it has.
        let observed: UInt64? = if let retainedFee {
            retainedFee
        } else {
            try? await winningFee(original)
        }
        guard var attempt = try currentAttempt(), attempt.id == original.id,
              attempt.walletId == original.walletId, attempt.status == .accepted, attempt.txid == txid,
              !attempt.localFollowupComplete
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
        if let rate = recovery.feeRate(for: txid), rate > 0 {
            context.feeRate = rate
        }
        var feeAdded = false
        if let fee = observed, !original.amountSats.addingReportingOverflow(fee).overflow {
            context.feeSats = fee
            // Kept as this transaction's own fee, which the follow-up writes for a later transaction
            if attempt.recoveryContext?.candidateFeeSats?[txid.lowercased()] == nil {
                var fees = attempt.recoveryContext?.candidateFeeSats ?? [:]
                fees[txid.lowercased()] = fee
                attempt.recoveryContext?.candidateFeeSats = fees
                feeAdded = true
            }
        }
        guard context != attempt.followupContext else {
            // Only the kept fee is new: a store that cannot take it does not hold the activity back
            if feeAdded, (try? store.save([attempt])) != nil {
                knownAttempt = attempt
            }
            return attempt
        }
        attempt.followupContext = context
        try store.save([attempt])
        knownAttempt = attempt
        return attempt
    }

    func acceptedRequestAttempt() throws -> OnchainSendAttempt? {
        guard nativeDispatchInProgress == nil else { return nil }
        return try currentAttempt().flatMap { $0.provesRequest && $0.status == .accepted && !$0.localFollowupComplete ? $0 : nil }
    }

    @discardableResult
    func resumeAcceptedRequestSend(requestId: PaykitPaymentRequest.ID, txid: String,
                                   onlyIfIncomplete: Bool = false) async throws -> Bool
    {
        guard nativeDispatchInProgress == nil, requestFollowupInProgress == nil,
              let attempt = try currentAttempt(), attempt.requestId == requestId, attempt.provesRequest, attempt.orderId == nil,
              attempt.status == .accepted, attempt.txid?.caseInsensitiveCompare(txid) == .orderedSame
        else { return false }
        if attempt.localFollowupComplete {
            return !onlyIfIncomplete
        }
        // Keep the transition owned across suspending activity/fee operations. A competing
        // reconciliation must neither repeat the write nor publish this call's completion.
        requestFollowupInProgress = attempt.id
        defer { requestFollowupInProgress = nil }
        let winner = try await winningFollowupAttempt(attempt)
        _ = try await localFollowup.save(winner)
        try acknowledgeLocalFollowup(txid: txid)
        return true
    }

    @discardableResult
    func resumeAcceptedTransfer(walletId: String) async throws -> Bool {
        guard nativeDispatchInProgress == nil, let attempt = try currentAttempt(), attempt.walletId == walletId,
              attempt.status == .accepted, attempt.requestId == nil, attempt.orderId != nil, attempt.txid != nil
        else { return false }
        return try await restoreAcceptedTransfer(attempt)
    }

    /// Blocktank no longer opens channels for paid orders, so an accepted funding keeps only its sent activity: no
    /// transfer record is created, and the attempt resolves so later sends are not blocked.
    private func restoreAcceptedTransfer(_ attempt: OnchainSendAttempt) async throws -> Bool {
        guard attempt.orderId != nil, let txid = attempt.txid else { return false }
        guard !attempt.localFollowupComplete else { return true }
        let attempt = try await winningFollowupAttempt(attempt)
        guard let context = attempt.followupContext else {
            throw OnchainSendAttemptError.localFollowupNotSaved
        }
        let fees = OnchainSendLocalFollowup.activityFees(attempt, txid: txid, context: context)
        try await CoreService.shared.activity.upsertPreActivityMetadata([BitkitCore.PreActivityMetadata(
            walletId: WalletScope.default, paymentId: txid, tags: context.tags, paymentHash: nil,
            txId: txid, address: attempt.address, isReceive: false, feeRate: UInt64(fees.feeRate),
            isTransfer: true, channelId: nil, createdAt: context.createdAt
        )])
        guard await CoreService.shared.activity.createSentOnchainActivityFromSendResult(
                  txid: txid, address: attempt.address, amount: attempt.settledAmountSats, fee: fees.feeSats,
                  feeRate: fees.feeRate, isTransfer: true, feeIsExact: fees.overwritesFee, feeRateIsExact: fees.overwritesRate
              ), let activity = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid),
              activity.txType == .sent, activity.isTransfer
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
        try acknowledgeLocalFollowup(txid: txid)
        publishResolution(OnchainSendLocalResolution(
            attemptId: attempt.id, walletId: attempt.walletId, txid: txid, amountSats: activity.value,
            contact: activity.contact, activity: activity
        ))
        return true
    }

    func resolvedAcceptedTransfer(context: OnchainSendPendingContext) async throws
        -> OnchainSendLocalResolution?
    {
        guard let attempt = try pendingAttempt(context: context), attempt.orderId != nil, attempt.requestId == nil,
              attempt.status == .accepted, let txid = attempt.txid,
              try await restoreAcceptedTransfer(attempt),
              let activity = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid),
              activity.txType == .sent, activity.isTransfer
        else { return nil }
        return OnchainSendLocalResolution(attemptId: attempt.id, walletId: attempt.walletId, txid: txid,
                                          amountSats: activity.value, contact: activity.contact, activity: activity)
    }

    /// Records that the payment's request has ended before its proof is removed.
    func approveRelease(_ expected: OnchainSendAttempt) throws -> OnchainSendAttempt {
        guard nativeDispatchInProgress == nil, var attempt = try currentAttempt(), attempt == expected,
              attempt.canBeAbandoned
        else { throw OnchainSendAttemptError.unresolved }
        attempt.releaseApproved = true
        try store.save([attempt])
        knownAttempt = attempt
        return attempt
    }

    /// Saves the release transaction before it is broadcast, so a later cancel can find it in the wallet. One that waits
    /// for a block needs no ended request and no approval: nothing is removed before it is confirmed.
    func recordRelease(_ expected: OnchainSendAttempt, txid: String, waitsForBlock: Bool = false) throws -> OnchainSendAttempt {
        guard nativeDispatchInProgress == nil, var attempt = try currentAttempt(), attempt == expected,
              waitsForBlock ? attempt.canCancelWithRemainingCoins : attempt.canBeAbandoned && attempt.releaseApproved == true,
              !attempt.containsCandidate(txid)
        else { throw OnchainSendAttemptError.unresolved }
        attempt.releaseTxid = txid.lowercased()
        attempt.releaseWaitsForBlock = waitsForBlock ? true : nil
        try store.save([attempt])
        knownAttempt = attempt
        return attempt
    }

    /// Takes back what `recordRelease` saved of a release that waits for a block, when it was not sent after all.
    func forgetRelease(_ expected: OnchainSendAttempt) throws {
        guard expected.releaseWaitsForBlock == true, nativeDispatchInProgress == nil, var attempt = try currentAttempt(),
              attempt == expected
        else { return }
        attempt.releaseTxid = nil
        attempt.releaseWaitsForBlock = nil
        try store.save([attempt])
        knownAttempt = attempt
    }

    /// Whether the cancel that waits for a block is out. One that was refused or dropped holds nothing. One whose state
    /// cannot be read counts as out.
    nonisolated static func isReleaseWaiting(_ attempt: OnchainSendAttempt, wallet: any OnchainSendWallet) async -> Bool {
        guard attempt.releaseWaitsForBlock == true, attempt.status != .accepted, let release = attempt.releaseTxid else { return false }
        switch try? await wallet.broadcastStatus(txids: [release]) {
        case .dropped, .unlisted: return false
        case .accepted, .unknown, nil: return true
        }
    }

    /// Broadcasts the saved release as the attempt's own work, so that `settle` writes nothing until its outcome is
    /// back: a transaction of the payment that the wallet still lists while the release replaces it is not the payment.
    ///
    /// When the journal cannot start it (other work on the attempt is under way, or the attempt changed), nothing was
    /// sent by this call and `PreparedOnchainSendNotSubmitted` says so, so that the caller frees the coins. The one
    /// exception is a release with the ID of one whose broadcast this process already entered: that one may be on its
    /// way, and its coins must not be freed.
    func broadcastRelease(_ expected: OnchainSendAttempt, _ prepared: PreparedOnchainSend) async throws -> OnchainSendOutcome {
        let txid = prepared.txid.lowercased()
        guard nativeDispatchInProgress == nil, let attempt = try? currentAttempt(), attempt == expected, attempt.releaseTxid == txid else {
            guard !releasesHandedOver.contains(txid) else { throw OnchainSendAttemptError.unresolved }
            throw PreparedOnchainSendNotSubmitted(underlying: OnchainSendAttemptError.unresolved)
        }
        nativeDispatchInProgress = attempt.id
        defer { dispatchEnded() }
        releasesHandedOver.insert(txid)
        do {
            let outcome = try await prepared.broadcast()
            if case .rejected = outcome {
                releasesHandedOver.remove(txid)
            }
            return outcome
        } catch let notSent as PreparedOnchainSendNotSubmitted {
            releasesHandedOver.remove(txid)
            throw notSent
        }
    }

    /// Whether a release with this ID was handed to the wallet for sending by this process and was neither refused
    /// nor reported as not sent. Its coins are never freed.
    func releaseMayBeOut(txid: String) -> Bool {
        releasesHandedOver.contains(txid.lowercased())
    }

    func clearBeforeDispatch(attemptId: UUID) throws {
        var attempts = try store.load()
        guard let index = attempts.firstIndex(where: { $0.id == attemptId && $0.status == .pending }),
              knownAttempt?.id != attemptId || knownAttempt?.status == .pending else { return }
        attempts.remove(at: index)
        try store.save(attempts)
        knownAttempt = nil
    }

    func acceptedRequestContext(requestId: PaykitPaymentRequest.ID, paymentIdentity: String? = nil) throws -> OnchainSendAttempt? {
        guard nativeDispatchInProgress == nil, let attempt = try currentAttempt(),
              attempt.requestId == requestId, attempt.provesRequest, attempt.status == .accepted,
              attempt.recoveryContext?.paymentIdentity == nil ||
              PubkyPublicKeyFormat.matches(attempt.recoveryContext?.paymentIdentity, paymentIdentity)
        else { return nil }
        return attempt
    }

    func acceptedTransactionId(for requestId: PaykitPaymentRequest.ID, paymentIdentity: String? = nil) throws -> String? {
        try acceptedRequestContext(requestId: requestId, paymentIdentity: paymentIdentity)?.txid
    }

    func hasAttempt(for requestId: PaykitPaymentRequest.ID) throws -> Bool {
        try currentAttempt()?.requestId == requestId
    }

    private func currentAttemptForPending() throws -> OnchainSendAttempt? {
        do { return try currentAttempt() }
        catch {
            guard let knownAttempt else { throw error }
            return knownAttempt
        }
    }

    func pendingContext(requestId: PaykitPaymentRequest.ID? = nil, txid: String? = nil) throws -> OnchainSendPendingContext? {
        guard let attempt = try currentAttemptForPending(), attempt.requestId == requestId,
              txid == nil ? attempt.blocksNewSend : attempt.containsCandidate(txid)
        else { return nil }
        return .init(attemptId: attempt.id, walletId: attempt.walletId, txid: txid ?? attempt.txid)
    }

    func pendingAttempt(context: OnchainSendPendingContext) throws -> OnchainSendAttempt? {
        try currentAttempt().flatMap {
            $0.id == context.attemptId && $0.walletId == context.walletId && $0.containsCandidate(context.txid) ? $0 : nil
        }
    }

    func ordinaryPendingContext(txid: String? = nil) throws -> OnchainSendPendingContext? {
        guard let attempt = try currentAttemptForPending(), attempt.requestId == nil, attempt.orderId == nil else { return nil }
        if let txid {
            guard attempt.containsCandidate(txid) else { return nil }
        } else {
            // A new unsent operation cannot acquire a previous completed result.
            guard attempt.blocksNewSend else { return nil }
        }
        return OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
    }

    func ordinaryPendingAttempt(context: OnchainSendPendingContext) throws -> OnchainSendAttempt? {
        try currentAttempt().flatMap {
            $0.id == context.attemptId && $0.walletId == context.walletId && $0.containsCandidate(context.txid) &&
                $0.requestId == nil && $0.orderId == nil ? $0 : nil
        }
    }

    /// The journal's attempt, to any address and in any state.
    func journalAttempt() throws -> OnchainSendAttempt? {
        try currentAttempt()
    }

    func blockingAttempt() throws -> OnchainSendAttempt? {
        try currentAttemptForPending().flatMap { $0.blocksNewSend ? $0 : nil }
    }

    func unresolvedAttempt(walletId: String) throws -> OnchainSendAttempt? {
        try currentAttempt().flatMap { $0.walletId == walletId && $0.blocksNewSend ? $0 : nil }
    }

    /// The transaction an event named, when it is the accepted payment whose follow-up is still owed.
    func acceptedTransaction(observed txid: String, walletId: String) throws -> String? {
        try acceptedTransaction(observed: [txid], walletId: walletId)
    }

    func acceptedTransactionWithOpenFollowup(walletId: String) throws -> String? {
        guard let attempt = try currentAttempt(), attempt.walletId == walletId, attempt.status == .accepted, attempt.blocksNewSend
        else { return nil }
        return attempt.txid
    }

    func acceptedTransaction(observed txids: Set<String>, walletId: String) throws -> String? {
        guard let attempt = try currentAttempt(), attempt.walletId == walletId, attempt.status == .accepted, attempt.blocksNewSend,
              let txid = attempt.txid, txids.contains(where: { $0.caseInsensitiveCompare(txid) == .orderedSame })
        else { return nil }
        return txid
    }

    /// Whether `txid` is a transaction of the payment that has no outcome yet. Such a transaction is not boosted from
    /// its activity: a boost there would add a transaction the journal does not know, and Send Pending has the retry.
    func isCandidateOfOpenAttempt(txid: String) -> Bool {
        guard let attempt = try? currentAttemptForPending() else { return false }
        return attempt.status.blocksNewSend && attempt.txid != nil && attempt.containsCandidate(txid)
    }

    /// Reads from the wallet what became of the attempt's transactions and records it. Returns the ID of the
    /// transaction that is the payment when the attempt became accepted by this call.
    ///
    /// It never concludes that nothing was sent and never removes an attempt: only a live `broadcast` can tell that.
    /// While a send, retry or cancel of this process is at work on the attempt it writes nothing, since that call
    /// records its own outcome. Nor before the wallet has looked everywhere once: until then it does not list
    /// transactions another wallet sent from the seed.
    @discardableResult
    func settle(using wallet: any OnchainSendWallet) async throws -> String? {
        try await settleNow(using: wallet, flight: nil)
    }

    /// `flight` is the attempt a retry of this process is at work on, nil for a caller that is none.
    private func settleNow(using wallet: any OnchainSendWallet, flight: UUID?) async throws -> String? {
        guard await isWalletComplete(),
              nativeDispatchInProgress == flight, let attempt = try currentAttempt(), attempt.status != .accepted,
              attempt.txid != nil, attempt.walletId == Self.walletId(index: wallet.currentWalletIndex)
        else { return nil }
        let status = try await wallet.broadcastStatus(txids: attempt.orderedCandidates)
        var payment: (txid: String, feeSats: UInt64?, paidSats: UInt64?)?
        if case let .accepted(txid, feeSats, isConfirmed) = status {
            // A cancel is out too, and either can win until one is in a block
            if !isConfirmed, await Self.isReleaseWaiting(attempt, wallet: wallet) {
                return nil
            }
            payment = (txid, feeSats, nil)
        } else if let inputs = attempt.recoveryContext?.inputs,
                  let spender = try await wallet.confirmedSpender(
                      of: inputs,
                      notIn: attempt.candidateTxids.union(attempt.releaseTxid.map { [$0] } ?? [])
                  ),
                  let paidSats = spender.paidSats(to: attempt.address)
        {
            // A confirmed transaction the journal does not know spent a coin of the payment and pays its address:
            // a retry whose ID was lost, or the same payment from another device. No transaction of the attempt can
            // confirm any more, so this one is the payment, with the amount it really pays.
            payment = (spender.txid, spender.feeSats, paidSats)
        }
        // The wallet was asked without holding the journal: act only if nothing else wrote meanwhile.
        guard nativeDispatchInProgress == flight, var current = try currentAttempt(), current == attempt else { return nil }
        guard let payment else {
            if status != .unlisted, current.status == .pending {
                // The wallet has a record of a transaction of the attempt, so it was handed over.
                current.status = .unknown
                try store.save([current])
                knownAttempt = current
            }
            return nil
        }
        let txid = current.storedCandidate(payment.txid) ?? payment.txid.lowercased()
        if !current.containsCandidate(txid) {
            current.recoveryContext?.candidateTxids.append(txid)
        }
        if let feeSats = payment.feeSats, current.recoveryContext?.candidateFeeSats?[txid.lowercased()] == nil {
            var fees = current.recoveryContext?.candidateFeeSats ?? [:]
            fees[txid.lowercased()] = feeSats
            current.recoveryContext?.candidateFeeSats = fees
        }
        if let paidSats = payment.paidSats, paidSats != current.amountSats {
            current.paidAmountSats = paidSats
            if current.paidShort {
                Logger.warn(
                    "A transaction pays \(paidSats) of the \(current.amountSats) sats a request asked for; no proof is written",
                    context: "OnchainSendAttempt"
                )
            }
        }
        current.status = .accepted
        current.txid = txid
        try store.save([current])
        knownAttempt = current
        return txid
    }

    /// Whether a confirmed transaction that is none of the attempt's spent one of its coins without paying its
    /// address, or a coin all of them spend is gone for good. None of the attempt's transactions can confirm then, so the
    /// attempt can end without a payment. A coin that is merely missing from the spendable coins proves nothing. A wallet that
    /// cannot tell throws, so that "cannot tell" is never taken for "not spent".
    nonisolated static func isSpentWithoutPayment(_ attempt: OnchainSendAttempt, wallet: any OnchainSendWallet) async throws -> Bool {
        guard attempt.status != .accepted, let inputs = attempt.recoveryContext?.inputs, !inputs.isEmpty else { return false }
        guard let spender = try await wallet.confirmedSpender(of: inputs, notIn: attempt.candidateTxids) else {
            return try await wallet.isCoinGone(attempt)
        }
        return spender.paidSats(to: attempt.address) == nil
    }

    /// Removes an attempt none of whose transactions can confirm any more: its coins were spent back to the wallet,
    /// or a confirmed transaction that does not pay its address spent one of them.
    func closeUnpayable(_ expected: OnchainSendAttempt) async throws {
        guard nativeDispatchInProgress == nil, let attempt = try currentAttempt(), attempt == expected,
              attempt.status != .accepted, attempt.txid != nil
        else { throw OnchainSendAttemptError.unresolved }
        try store.save([])
        knownAttempt = nil
        // None of its transactions becomes an activity: what was stored for them goes too.
        for txid in attempt.orderedCandidates {
            await localFollowup.unstage(txid: txid)
        }
    }
}
