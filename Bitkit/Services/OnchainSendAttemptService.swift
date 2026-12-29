import BitkitCore
import Combine
import Foundation
import LDKNode

protocol OnchainSending {
    var currentWalletIndex: Int { get }
    var onchainDispatchNode: AnyObject? { get }
    /// The coins the wallet can spend now, nil when the sender cannot tell.
    func spendableOnchainInputs() async throws -> Set<OnchainSendInput>?
    /// Runs `action` before the node stops, while its wallet is still the live one.
    func beforeOnchainNodeStops(_ action: @escaping () async -> Void)
    func prepareOnchainSend(address: String, sats: UInt64, satsPerVbyte: UInt32,
                            utxosToSpend: [SpendableUtxo]?, isMaxAmount: Bool,
                            expectedWalletIndex: Int, expectedNode: AnyObject?) async throws
        -> PreparedOnchainSendDispatch
}

extension OnchainSending {
    func spendableOnchainInputs() async throws -> Set<OnchainSendInput>? {
        nil
    }

    func beforeOnchainNodeStops(_: @escaping () async -> Void) {}
}

extension LightningService: OnchainSending {
    func spendableOnchainInputs() async throws -> Set<OnchainSendInput>? {
        try await Self.waitForWalletSync()
        return try await Set(listSpendableOutputs().map { OnchainSendInput(txid: $0.outpoint.txid, vout: $0.outpoint.vout) })
    }

    func beforeOnchainNodeStops(_ action: @escaping () async -> Void) {
        beforeNodeStop = action
    }

    func prepareOnchainSend(
        address: String, sats: UInt64, satsPerVbyte: UInt32,
        utxosToSpend: [SpendableUtxo]?, isMaxAmount: Bool,
        expectedWalletIndex: Int, expectedNode: AnyObject?
    ) async throws -> PreparedOnchainSendDispatch {
        guard let node = onchainDispatchNode as? Node else { throw NodeError.NotRunning(message: "Node not set up") }
        try await Self.waitForWalletSync()
        let (prepared, txid, inputs, recipientAmountSats, miningFeeSats) = try await ServiceQueue.background(.ldk, wrapErrors: false) {
            guard self.currentWalletIndex == expectedWalletIndex, self.onchainDispatchNode === node, expectedNode === node else {
                throw NodeError.NotRunning(message: "Wallet or node changed before on-chain preparation")
            }
            let prepared: PreparedOnchainSend = if isMaxAmount {
                try node.onchainPayment().prepareSendAllToAddress(
                    address: address, retainReserves: true,
                    feeRate: .fromSatPerKwu(satKwu: max(UInt64(satsPerVbyte) * 250, 253))
                )
            } else {
                try node.onchainPayment().prepareSendToAddress(
                    address: address, amountSats: sats,
                    feeRate: .fromSatPerKwu(satKwu: max(UInt64(satsPerVbyte) * 250, 253)), utxosToSpend: utxosToSpend
                )
            }
            return (prepared, prepared.txid(), prepared.inputs().map { OnchainSendInput(txid: $0.txid, vout: $0.vout) },
                    prepared.recipientAmountSats(), prepared.miningFeeSats())
        }
        return PreparedOnchainSendDispatch(
            txid: txid, inputs: inputs, recipientAmountSats: recipientAmountSats, miningFeeSats: miningFeeSats,
            broadcast: { beforeSubmission in
                try await ServiceQueue.background(.ldk, wrapErrors: false) {
                    do {
                        guard self.currentWalletIndex == expectedWalletIndex, self.onchainDispatchNode === node, expectedNode === node else {
                            throw NodeError.NotRunning(message: "Wallet or node changed before on-chain dispatch")
                        }
                        try beforeSubmission()
                    } catch {
                        throw PreparedOnchainSendNotSubmitted(underlying: error)
                    }
                    return try prepared.broadcast()
                }
            }
        )
    }
}

/// The Paykit v0.1 payment request a stored attempt paid. Kept so such an attempt still decodes as a request payment rather
/// than an ordinary send; Paykit v0.2 requests come back with their own flow.
struct OnchainSendRequestID: Codable, Hashable {
    let paymentRequestId: String
    let counterparty: String
    let billingPeriodStartsAt: Date?
}

/// The wallet side of cancelling a payment: proving that none of its transactions reached the network, and spending
/// its coins back to the wallet so that none of them can confirm later.
protocol OnchainReleasing {
    func onchainCandidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt) async throws -> Bool
    func walletKnowsTransaction(_ txid: String) async -> Bool
    /// Whether a transaction that is not a candidate already spent one of the original's coins.
    func originalCoinSpentElsewhere(_ attempt: OnchainSendAttempt) async throws -> Bool
    func prepareRelease(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSendDispatch
}

extension LightningService: OnchainReleasing {
    /// The release pays a small fixed amount to a new wallet address; the rest of the coins return as change, so the
    /// fee comes out of the whole input value however small the payment was.
    static let releaseAmountSats: UInt64 = 1000

    func onchainCandidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt) async throws -> Bool {
        try await onchainCandidatesNeverReachedNetwork(attempt, syncTimeout: .seconds(30))
    }

    func originalCoinSpentElsewhere(_ attempt: OnchainSendAttempt) async throws -> Bool {
        guard let original = attempt.recoveryContext?.inputs, !original.isEmpty else { return false }
        let spendable = try await Set(listSpendableOutputs().map { OnchainSendInput(txid: $0.outpoint.txid, vout: $0.outpoint.vout) })
        return original.contains { !spendable.contains($0) }
    }

    func walletKnowsTransaction(_ txid: String) async -> Bool {
        guard let node = onchainDispatchNode as? Node else { return false }
        return await (try? ServiceQueue.background(.ldk, wrapErrors: false) { node.getTransactionDetails(txid: txid) != nil }) ?? false
    }

    /// Spends the original's coins back to the wallet at a fee above every candidate's, so the release replaces any
    /// copy of the original a node still holds, and no candidate can confirm once it does.
    func prepareRelease(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSendDispatch {
        guard attempt.walletId == OnchainSendAttemptService.walletId(index: currentWalletIndex),
              let recovery = attempt.recoveryContext, !recovery.inputs.isEmpty
        else { throw OnchainSendAttemptError.retryUnavailable }
        let original = Set(recovery.inputs)
        let confirmedTxids = await Set(listPayments()?.compactMap { payment -> String? in
            guard case let .onchain(txid, .confirmed) = payment.kind else { return nil }
            return txid
        } ?? [])
        let inputSets = try await OnchainSendAttemptService.releaseInputSets(
            spendable: listSpendableOutputs(), original: original, confirmedTxids: confirmedTxids
        )
        guard let originalCount = inputSets.first?.count else { throw OnchainSendAttemptError.retryUnavailable }
        let address = try await ReceiveAddressReservationStore.shared.nextSavingsAddress { try await newAddress() }
        var lastError: Error = OnchainSendAttemptError.retryConstruction
        for utxos in inputSets {
            var feeRate = max(recovery.satsPerVbyte, recovery.candidateFeeRates?.values.max() ?? 0) + 2
            for _ in 0 ..< 4 {
                let prepared: PreparedOnchainSendDispatch
                do {
                    prepared = try await prepareOnchainSend(
                        address: address, sats: Self.releaseAmountSats, satsPerVbyte: feeRate, utxosToSpend: utxos,
                        isMaxAmount: false, expectedWalletIndex: currentWalletIndex, expectedNode: onchainDispatchNode
                    )
                } catch {
                    // These coins cannot fund the release at this fee; try the next, larger set.
                    lastError = error
                    break
                }
                // Every spendable original coin must go, so no candidate can still confirm.
                guard Set(utxos.prefix(originalCount).map { OnchainSendInput(txid: $0.outpoint.txid, vout: $0.outpoint.vout) })
                    .isSubset(of: prepared.inputs)
                else { throw OnchainSendAttemptError.retryConstruction }
                if OnchainSendAttemptService.releaseOutbids(prepared, attempt) {
                    return prepared
                }
                feeRate *= 2
            }
        }
        throw lastError
    }
}

extension LightningService {
    /// Syncs the on-chain wallet, then checks that the wallet knows none of the payment's transactions while it still
    /// knows the transactions its coins came from. A candidate that reached the mempool or the chain spends wallet
    /// coins, so a sync adds it to the wallet.
    func onchainCandidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt, syncTimeout: Duration) async throws -> Bool {
        guard attempt.walletId == OnchainSendAttemptService.walletId(index: currentWalletIndex),
              let node = onchainDispatchNode as? Node, let inputs = attempt.recoveryContext?.inputs, !inputs.isEmpty
        else { return false }
        // The requested sync runs after any sync already in flight, one at a time, so its success proves a
        // fresh view. Failing that, an on-chain sync that finishes later than the one read here also counts.
        let previousSync = node.status().latestOnchainWalletSyncTimestamp ?? 0
        let requestedSync = RequestedSyncResult()
        Task {
            if await (try? self.sync()) != nil {
                await requestedSync.markSucceeded()
            }
        }
        let deadline = ContinuousClock.now + syncTimeout
        while true {
            let requestedSyncSucceeded = await requestedSync.succeeded
            if OnchainSendAttemptService.isOnchainSync(
                node.status().latestOnchainWalletSyncTimestamp, after: previousSync, requestedSyncSucceeded: requestedSyncSucceeded
            ) {
                break
            }
            guard ContinuousClock.now < deadline else { throw OnchainSendAbandonError.syncUnavailable }
            try await Task.sleep(for: .milliseconds(500))
        }
        // The timestamp moves before every wallet is synced, so the check waits for the sync to end.
        try await Self.waitForWalletSync()
        return try await ServiceQueue.background(.ldk, wrapErrors: false) {
            guard self.onchainDispatchNode === node,
                  attempt.candidateTxids.allSatisfy({ node.getTransactionDetails(txid: $0) == nil }) else { return false }
            return inputs.allSatisfy { node.getTransactionDetails(txid: $0.txid) != nil }
        }
    }
}

struct OnchainSendInput: Codable, Equatable, Hashable {
    let txid: String
    let vout: UInt32

    var utxo: SpendableUtxo {
        SpendableUtxo(outpoint: OutPoint(txid: Txid(txid), vout: vout), valueSats: 0)
    }
}

/// Produced only by the adapter before entering the native broadcast call.
struct PreparedOnchainSendNotSubmitted: Error {
    let underlying: Error
}

struct PreparedOnchainSendDispatch {
    let txid: String
    let inputs: [OnchainSendInput]
    let recipientAmountSats: UInt64
    var miningFeeSats: UInt64?
    /// Runs `beforeSubmission` as its last step before the broadcast, which doesn't happen when that throws.
    let broadcast: (_ beforeSubmission: @escaping () throws -> Void) async throws -> OnchainSendResult
}

struct OnchainSendRecoveryContext: Codable, Equatable {
    let inputs: [OnchainSendInput]
    let satsPerVbyte: UInt32
    let paymentIdentity: String?
    var candidateTxids: [String]
    var candidateFeeRates: [String: UInt32]? = nil
    var candidateFeeSats: [String: UInt64]? = nil

    func feeRate(for txid: String) -> UInt32? {
        if let rate = candidateFeeRates?[txid.lowercased()] {
            return rate > 0 ? rate : nil
        }
        return candidateTxids.first?.caseInsensitiveCompare(txid) == .orderedSame ? satsPerVbyte : nil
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
        case .retryUnavailable:
            t("wallet__onchain_retry_unavailable")
        case let .preDispatch(error):
            error.localizedDescription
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
    let requestId: OnchainSendRequestID?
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
    /// Set once its release was approved, so one cut short after its proof was removed can finish.
    var releaseApproved: Bool? = nil
    /// The transaction spending the original's coins back to the wallet, saved before it is broadcast.
    var releaseTxid: String? = nil
    /// Set on a transfer from savings to the Spark deposit address, which pays no order.
    var sparkFunding: Bool? = nil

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
        Set(([txid].compactMap { $0 } + (recoveryContext?.candidateTxids ?? [])).map { $0.lowercased() })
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

    var canRetrySamePayment: Bool {
        guard status == .pending || status == .unknown || status == .rejected, let recovery = recoveryContext,
              !recovery.inputs.isEmpty, let txid, recovery.candidateTxids.contains(txid)
        else { return false }
        // A v0.1 request can no longer be paid.
        return requestId == nil || paykitAttemptId != nil
    }

    /// The Paykit v0.2 payment this send is, nil for any other send.
    var paykitAttemptId: String? {
        requestId.flatMap { $0.counterparty == PaykitLivePaymentRails.requestCounterparty ? $0.paymentRequestId : nil }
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
/// reviewed. The service keeps that transaction, so the approval of this fee sends it and not another one.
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
    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity
}

struct OnchainSendLocalFollowup: OnchainSendLocalFollowupHandling {
    static func observedFee(_ attempt: OnchainSendAttempt) async throws -> UInt64? {
        let service = LightningService.shared
        guard attempt.walletId == OnchainSendAttemptService.walletId(index: service.currentWalletIndex),
              let node = service.onchainDispatchNode as? Node, let txid = attempt.txid
        else {
            throw OnchainSendAttemptError.localFollowupNotSaved
        }
        return try await ServiceQueue.background(.ldk, wrapErrors: false) {
            guard attempt.walletId == OnchainSendAttemptService.walletId(index: service.currentWalletIndex),
                  service.onchainDispatchNode === node,
                  let details = node.getTransactionDetails(txid: txid) else { return nil }
            guard Set(details.inputs.map { OnchainSendInput(txid: $0.txid, vout: $0.vout) }) == Set(attempt.recoveryContext?.inputs ?? []) else {
                throw OnchainSendAttemptError.localFollowupNotSaved
            }
            return try exactFee(details: details, previous: { node.getTransactionDetails(txid: $0) })
        }
    }

    static func exactFee(details: LDKNode.TransactionDetails,
                         previous: (String) -> LDKNode.TransactionDetails?) throws -> UInt64?
    {
        var inputTotal: UInt64 = 0
        var outputTotal: UInt64 = 0
        guard !details.inputs.isEmpty,
              Set(details.inputs.map { OnchainSendInput(txid: $0.txid, vout: $0.vout) }).count == details.inputs.count
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
        for input in details.inputs {
            guard let parent = previous(input.txid) else { return nil }
            let outputs = parent.outputs.filter { $0.n == input.vout }
            guard outputs.count == 1, let value = outputs.first?.value, value >= 0,
                  !inputTotal.addingReportingOverflow(UInt64(value)).overflow
            else {
                throw OnchainSendAttemptError.localFollowupNotSaved
            }
            inputTotal += UInt64(value)
        }
        for output in details.outputs {
            guard output.value >= 0, !outputTotal.addingReportingOverflow(UInt64(output.value)).overflow else {
                throw OnchainSendAttemptError.localFollowupNotSaved
            }
            outputTotal += UInt64(output.value)
        }
        guard inputTotal >= outputTotal else { throw OnchainSendAttemptError.localFollowupNotSaved }
        return inputTotal - outputTotal
    }

    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        guard let txid = attempt.txid, attempt.status == .accepted else { throw OnchainSendAttemptError.localFollowupNotSaved }
        let activity = CoreService.shared.activity
        if let context = attempt.followupContext {
            try await activity.upsertPreActivityMetadata([BitkitCore.PreActivityMetadata(
                walletId: WalletScope.default, paymentId: txid, tags: context.tags, paymentHash: nil,
                txId: txid, address: attempt.address, isReceive: false, feeRate: UInt64(context.feeRate),
                isTransfer: false, channelId: nil, createdAt: context.createdAt
            )])
            guard await activity.createSentOnchainActivityFromSendResult(
                txid: txid, address: attempt.address, amount: attempt.amountSats,
                fee: context.feeSats, feeRate: context.feeRate, contact: context.contact,
                feeIsExact: attempt.recoveryContext.map { $0.candidateTxids.first?.caseInsensitiveCompare(txid) != .orderedSame } ?? false,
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
}

actor OnchainSendAttemptService {
    static let shared = OnchainSendAttemptService()

    /// The coin sets a release tries, smallest first: the original's coins alone, then with the wallet's other coins
    /// added one at a time, largest first. A small payment's coins may not cover the release's output and higher fee;
    /// growing one coin at a time stops at the first set that can pay, so dust coins join only when nothing smaller would.
    /// Only confirmed coins join the original's: nodes holding a candidate refuse a replacement that adds an unconfirmed
    /// input (BIP125 rule 2), and an unconfirmed parent can still be replaced or evicted.
    static func releaseInputSets(
        spendable: [SpendableUtxo], original: Set<OnchainSendInput>, confirmedTxids: Set<String>
    ) -> [[SpendableUtxo]] {
        let isOriginal = { (utxo: SpendableUtxo) in original.contains(OnchainSendInput(txid: utxo.outpoint.txid, vout: utxo.outpoint.vout)) }
        let originals = spendable.filter(isOriginal)
        guard !originals.isEmpty else { return [] }
        let others = spendable.filter { !isOriginal($0) && confirmedTxids.contains($0.outpoint.txid) }.sorted { $0.valueSats > $1.valueSats }
        // Each set starts with every original coin, so a release spends them all.
        return (0 ... others.count).map { originals + others.prefix($0) }
    }

    /// A release must spend at least one of the original's coins, and pay more than any candidate, so it replaces a
    /// candidate a node may still hold.
    static func releaseOutbids(_ prepared: PreparedOnchainSendDispatch, _ attempt: OnchainSendAttempt) -> Bool {
        guard let recovery = attempt.recoveryContext, let fee = prepared.miningFeeSats,
              !Set(recovery.inputs).isDisjoint(with: prepared.inputs)
        else { return false }
        // A backup without per-candidate fees still bounds a retry's fee: it spends the same coins to the same output,
        // so it has the original's size at its own rate.
        let originalFee = attempt.followupContext?.feeSats ?? 0
        let originalRate = UInt64(max(recovery.satsPerVbyte, 1))
        let scaledFee = (recovery.candidateFeeRates?.values.max()).map { (originalFee * UInt64($0) + originalRate - 1) / originalRate } ?? 0
        let candidateFee = max(recovery.candidateFeeSats?.values.max() ?? 0, originalFee, scaledFee)
        return fee > candidateFee
    }

    /// The sync requested for a check proves a fresh view once it succeeds. Otherwise only a sync that finished later
    /// than the one read before the request counts; one finished in the same second may predate it.
    static func isOnchainSync(_ latest: UInt64?, after previous: UInt64, requestedSyncSucceeded: Bool = false) -> Bool {
        requestedSyncSucceeded || (latest ?? 0) > previous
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
    private let store: any OnchainSendAttemptStoring
    private let legacyPaykit: LegacyPaykitWalletBackup.Storage
    private var knownAttempt: OnchainSendAttempt?
    private var heldCandidate: HeldCandidate?
    private weak var stoppingNode: AnyObject?
    private var nativeDispatchInProgress: UUID?
    private var requestFollowupInProgress: UUID?
    private var ordinaryFollowupInProgress: UUID?
    private var transferFollowupInProgress: UUID?

    init(
        store: any OnchainSendAttemptStoring = OnchainSendAttemptStore(),
        localFollowup: any OnchainSendLocalFollowupHandling = OnchainSendLocalFollowup(),
        winningFee: @escaping (OnchainSendAttempt) async throws -> UInt64? = OnchainSendLocalFollowup.observedFee,
        legacyPaykit: LegacyPaykitWalletBackup.Storage = .keychain
    ) {
        self.legacyPaykit = legacyPaykit
        self.localFollowup = localFollowup
        self.winningFee = winningFee
        self.store = store
    }

    /// The unresolved send the wallet backup carries, nil once nothing blocks a new send. An unsigned send defers the
    /// backup: it may still be broadcast, and a backup without its prepared receipt could not recover it.
    func backupSnapshot(wallet: OnchainSendAttemptBackup.Wallet) throws -> OnchainSendAttemptBackup? {
        guard nativeDispatchInProgress == nil else { throw OnchainSendAttemptError.unresolved }
        guard let attempt = try currentAttempt(), attempt.blocksNewSend else { return nil }
        if attempt.status == .pending, attempt.txid == nil,
           attempt.recoveryContext?.inputs.isEmpty != false,
           attempt.recoveryContext?.candidateTxids.isEmpty != false
        {
            throw OnchainSendAttemptError.unresolved
        }
        let wire = try OnchainSendAttemptBackup(attempt, wallet: wallet)
        _ = try wire.restored(wallet: wallet)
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
            // A local release approval and its transaction are not part of the shared backup record.
            previous.releaseApproved = nil
            previous.releaseTxid = nil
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
        let prepared: PreparedOnchainSendDispatch
        let payment: Payment
        /// The node that prepared it, the only one that can send it.
        let node: AnyObject?

        struct Payment: Equatable {
            let walletIndex: Int
            let address: String
            let amountSats: UInt64
            let satsPerVbyte: UInt32
            let inputs: Set<OnchainSendInput>?
            let isMaxAmount: Bool
            let requestId: OnchainSendRequestID?
            let paymentIdentity: String?
        }
    }

    /// Drops the transaction kept for a renewed approval, as when its send flow is left or its node stops. With a
    /// `txid`, only that transaction is dropped.
    func discardHeldCandidate(txid: String? = nil) {
        guard txid == nil || heldCandidate?.prepared.txid == txid else { return }
        heldCandidate = nil
    }

    /// Dropping a kept transaction persists through the wallet that prepared it, so it is dropped before that wallet's
    /// node stops, and a send still preparing on that node keeps nothing afterwards.
    private func nodeStopping(_ node: AnyObject?) {
        heldCandidate = nil
        stoppingNode = node
    }

    /// - Parameters:
    ///   - reviewedMiningFeeSats: The mining fee the user approved. A prepared transaction paying more is kept and
    ///     refused with `OnchainSendFeeIncreased` before any broadcast side effect.
    ///   - reapprovedCandidateTxid: The kept transaction the user approved at its actual fee. Only that transaction is
    ///     sent; when it cannot be, the send fails with `OnchainSendCandidateUnavailable`.
    func send(
        using lightningService: any OnchainSending,
        address: String,
        amountSats: UInt64,
        satsPerVbyte: UInt32,
        utxosToSpend: [SpendableUtxo]?,
        isMaxAmount: Bool,
        requestId: OnchainSendRequestID? = nil,
        orderId: String? = nil,
        paymentIdentity: String? = nil,
        followupContext: OnchainSendFollowupContext? = nil,
        transferContext: OnchainSendTransferContext? = nil,
        isSparkFunding: Bool = false,
        approvedMiningFeeSats: UInt64? = nil,
        reviewedMiningFeeSats: UInt64? = nil,
        reapprovedCandidateTxid: String? = nil,
        beforeBroadcastAttempt: () async throws -> Void = {},
        beforeSubmission: @escaping () throws -> Void = {},
        onPrepared: (_ candidateTxid: String) throws -> Void = { _ in },
        onPreDispatchFailure: (Error) async throws -> Void = { _ in throw OnchainSendAttemptError.preDispatchCleanupFailed }
    ) async throws -> OnchainSendResult {
        guard nativeDispatchInProgress == nil else { throw OnchainSendAttemptError.blocked(try? currentAttempt()) }
        let walletIndex = lightningService.currentWalletIndex
        let dispatchNode = lightningService.onchainDispatchNode
        // Every send either sends the kept transaction or drops it, so it never outlives a later spend of its coins.
        let held = heldCandidate
        heldCandidate = nil
        if let prior = try currentAdmissionAttempt(), prior.status == .accepted, let txid = prior.txid,
           prior.walletId == Self.walletId(index: walletIndex),
           prior.recoveryContext?.paymentIdentity == nil || prior.recoveryContext?.paymentIdentity == paymentIdentity,
           (requestId != nil && prior.requestId == requestId) || (orderId != nil && prior.orderId == orderId)
        {
            return .accepted(txid: txid)
        }
        let payment = HeldCandidate.Payment(
            walletIndex: walletIndex, address: address, amountSats: amountSats, satsPerVbyte: satsPerVbyte,
            inputs: utxosToSpend.map { Set($0.map { OnchainSendInput(txid: $0.outpoint.txid, vout: $0.outpoint.vout) }) },
            isMaxAmount: isMaxAmount, requestId: requestId, paymentIdentity: paymentIdentity
        )
        var reapproved: PreparedOnchainSendDispatch?
        if let reapprovedCandidateTxid {
            // Checked before admission, so a transaction that cannot be sent leaves no attempt and starts no request payment.
            guard let held, held.prepared.txid == reapprovedCandidateTxid, held.payment == payment, held.node === dispatchNode
            else {
                throw OnchainSendAttemptError.preDispatch(OnchainSendCandidateUnavailable())
            }
            reapproved = held.prepared
        }
        if reviewedMiningFeeSats != nil {
            lightningService.beforeOnchainNodeStops { [weak self, weak dispatchNode] in await self?.nodeStopping(dispatchNode) }
        }
        let attemptId = try beforeAdmission {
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
        nativeDispatchInProgress = attemptId
        defer { nativeDispatchInProgress = nil }
        let prepared: PreparedOnchainSendDispatch
        do {
            if let reapproved {
                // The approved transaction is sent as it is, or not at all.
                try checkWallet(lightningService, index: walletIndex, node: dispatchNode)
                if let spendable = try await lightningService.spendableOnchainInputs(),
                   !Set(reapproved.inputs).isSubset(of: spendable)
                {
                    throw OnchainSendCandidateUnavailable()
                }
                prepared = reapproved
            } else {
                prepared = try await lightningService.prepareOnchainSend(
                    address: address, sats: amountSats, satsPerVbyte: satsPerVbyte,
                    utxosToSpend: utxosToSpend, isMaxAmount: isMaxAmount,
                    expectedWalletIndex: walletIndex, expectedNode: dispatchNode
                )
            }
            do {
                try validateReceipt(prepared, amount: isMaxAmount && requestId == nil ? nil : amountSats,
                                    inputs: isMaxAmount ? nil : utxosToSpend?
                                        .map { OnchainSendInput(txid: $0.outpoint.txid, vout: $0.outpoint.vout) })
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
                    if miningFee > reviewedMiningFeeSats {
                        // A node that began stopping while this was prepared can no longer send it.
                        guard lightningService.onchainDispatchNode === dispatchNode, stoppingNode !== dispatchNode else {
                            throw OnchainSendCandidateUnavailable()
                        }
                        heldCandidate = HeldCandidate(prepared: prepared, payment: payment, node: dispatchNode)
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
                    candidateFeeSats: prepared.miningFeeSats.map { [prepared.txid.lowercased(): $0] }
                )
                try store.save([attempt])
                knownAttempt = attempt
                // The caller keeps the txid too before anything is broadcast, so a crash after the broadcast still names it.
                try onPrepared(prepared.txid)
            }
            try await beforeBroadcastAttempt()
            try checkWallet(lightningService, index: walletIndex, node: dispatchNode)
        } catch {
            if case OnchainSendAttemptError.preDispatchCleanupFailed = error {
                throw OnchainSendAttemptError.unresolved
            }
            let preDispatchError = error
            do { try clearBeforeDispatch(attemptId: attemptId) }
            catch { throw OnchainSendAttemptError.unresolved }
            throw OnchainSendAttemptError.preDispatch(preDispatchError)
        }

        if let winner = try winningResult(attemptId: attemptId) {
            return winner
        }
        let result: OnchainSendResult
        // Once broadcast starts, any thrown error is ambiguous. Never release its receipt.
        do {
            result = try await normalized(
                broadcast(prepared, isSparkFunding: isSparkFunding, beforeSubmission: beforeSubmission), candidate: prepared.txid
            )
        } catch let failure as PreparedOnchainSendNotSubmitted {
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
        return (try? winningResult(attemptId: attemptId)) ?? result
    }

    func retrySamePayment(
        using sender: any OnchainSending, context: OnchainSendPendingContext, satsPerVbyte: UInt32? = nil,
        beforeSubmission: @escaping () throws -> Void = {},
        approvePrepared: (PreparedOnchainSendDispatch) async throws -> Void = { _ in },
        authorize: (OnchainSendAttempt, UInt32) async throws -> Void
    ) async throws -> OnchainSendResult {
        guard nativeDispatchInProgress == nil, let original = try currentAttempt(),
              original.id == context.attemptId, original.walletId == context.walletId,
              original.containsCandidate(context.txid), original.canRetrySamePayment,
              let recovery = original.recoveryContext
        else { throw OnchainSendAttemptError.unresolved }
        let index = sender.currentWalletIndex
        let node = sender.onchainDispatchNode
        guard original.walletId == Self.walletId(index: index) else { throw OnchainSendAttemptError.unresolved }
        nativeDispatchInProgress = original.id
        defer { nativeDispatchInProgress = nil }
        let authorizedFeeRate = satsPerVbyte ?? recovery.satsPerVbyte
        guard authorizedFeeRate > 0, authorizedFeeRate <= 999 else { throw OnchainSendAttemptError.unresolved }
        // Send-all already spends the original inputs minus its fee. A bump cannot
        // preserve both the exact input set and the original recipient amount.
        guard !original.isMaxAmount || authorizedFeeRate == recovery.satsPerVbyte else {
            throw OnchainSendAttemptError.retryConstruction
        }
        try checkWallet(sender, index: index, node: node)
        if let winner = try winningResult(attemptId: original.id) {
            return winner
        }
        let prepared: PreparedOnchainSendDispatch
        do {
            let receipt = try await sender.prepareOnchainSend(
                address: original.address, sats: original.amountSats, satsPerVbyte: authorizedFeeRate,
                utxosToSpend: recovery.inputs.map(\.utxo), isMaxAmount: false,
                expectedWalletIndex: index, expectedNode: node
            )
            prepared = receipt
            do { try validateReceipt(prepared, amount: original.amountSats, inputs: recovery.inputs) }
            catch { throw OnchainSendAttemptError.retryConstruction }
        } catch let error as NodeError {
            switch error {
            case .InsufficientFunds, .OnchainTxCreationFailed, .InvalidAmount, .WalletOperationFailed:
                throw OnchainSendAttemptError.retryConstruction
            default: throw OnchainSendAttemptError.retryUnavailable
            }
        } catch let error as OnchainSendAttemptError { throw error }
        catch { throw OnchainSendAttemptError.retryUnavailable }
        try checkWallet(sender, index: index, node: node)
        if let winner = try winningResult(attemptId: original.id) {
            return winner
        }
        guard var attempt = try currentAttempt(), attempt.id == original.id,
              attempt.recoveryContext == recovery
        else { throw OnchainSendAttemptError.unresolved }
        let addedCandidate = !attempt.containsCandidate(prepared.txid)
        if addedCandidate {
            attempt.recoveryContext?.candidateTxids.append(prepared.txid)
        }
        if let previousRate = attempt.recoveryContext?.candidateFeeRates?[prepared.txid.lowercased()],
           previousRate != authorizedFeeRate
        {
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
                throw OnchainSendAttemptError.unresolved
            }
            if attempt.recoveryContext?.candidateFeeSats == nil {
                attempt.recoveryContext?.candidateFeeSats = [:]
            }
            attempt.recoveryContext?.candidateFeeSats?[prepared.txid.lowercased()] = fee
        }
        // Keep the original rejected/unknown state until a real new outcome arrives.
        // A crash here still recognizes both possible payments and cannot unlock the wallet.
        try store.save([attempt])
        knownAttempt = attempt
        // One authorization, after preparation and immediately before native dispatch.
        // It validates the original payer/request/order and the chosen fee policy without
        // repeating initial proof-start/consume side effects.
        do {
            try Task.checkCancellation()
            try await approvePrepared(prepared)
            try Task.checkCancellation()
            try await authorize(attempt, authorizedFeeRate)
            try Task.checkCancellation()
            try checkWallet(sender, index: index, node: node)
            if let winner = try winningResult(attemptId: original.id) {
                try discardUnsubmittedRetryCandidate(prepared.txid, attemptId: original.id, wasAdded: addedCandidate)
                return winner
            }
        } catch {
            // The native dispatch closure has not been entered. Remove only the new
            // candidate from this retry; earlier submitted candidates remain guarded.
            do { try discardUnsubmittedRetryCandidate(prepared.txid, attemptId: original.id, wasAdded: addedCandidate) }
            catch { throw OnchainSendAttemptError.unresolved }
            throw error
        }
        let result: OnchainSendResult
        do {
            result = try await normalized(
                broadcast(prepared, isSparkFunding: original.isSparkFunding, beforeSubmission: beforeSubmission), candidate: prepared.txid
            )
        } catch let failure as PreparedOnchainSendNotSubmitted {
            do {
                try discardUnsubmittedRetryCandidate(prepared.txid, attemptId: original.id, wasAdded: addedCandidate)
            } catch {
                throw OnchainSendAttemptError.unresolved
            }
            if let winner = try winningResult(attemptId: original.id) {
                return winner
            }
            throw OnchainSendAttemptError.preDispatch(failure.underlying)
        } catch {
            result = .unknown(txid: prepared.txid)
        }
        do { try record(result, attemptId: original.id) }
        catch { Logger.warn("Could not persist the known recovery outcome; original inputs remain guarded", context: "OnchainSendAttempt") }
        return (try? winningResult(attemptId: original.id)) ?? result
    }

    /// Every payment goes out here. A funding of Spark moves money from Savings to it, so the balance forgets what it holds
    /// besides Spark's, before the funding goes out and once the call has ended.
    private func broadcast(
        _ prepared: PreparedOnchainSendDispatch, isSparkFunding: Bool, beforeSubmission: @escaping () throws -> Void
    ) async throws -> OnchainSendResult {
        if isSparkFunding {
            WalletViewModel.forgetSatsWithoutSpark()
        }
        defer {
            if isSparkFunding {
                WalletViewModel.forgetSatsWithoutSpark()
            }
        }
        return try await prepared.broadcast(beforeSubmission)
    }

    private func discardUnsubmittedRetryCandidate(_ txid: String, attemptId: UUID, wasAdded: Bool) throws {
        guard wasAdded else { return }
        guard var current = try currentAttempt(), current.id == attemptId, var recovery = current.recoveryContext else {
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
        current.recoveryContext = recovery
        try store.save([current])
        knownAttempt = current
    }

    private func checkWallet(_ sender: any OnchainSending, index: Int, node: AnyObject?) throws {
        guard sender.currentWalletIndex == index, sender.onchainDispatchNode === node else {
            throw NodeError.NotRunning(message: "Wallet or node changed before on-chain dispatch")
        }
    }

    private func validateReceipt(_ prepared: PreparedOnchainSendDispatch, amount: UInt64?, inputs: [OnchainSendInput]?) throws {
        guard prepared.txid.count == 64, prepared.txid.allSatisfy(\.isHexDigit),
              prepared.recipientAmountSats > 0, amount == nil || amount == prepared.recipientAmountSats,
              !prepared.inputs.isEmpty, Set(prepared.inputs).count == prepared.inputs.count,
              prepared.inputs.allSatisfy({ $0.txid.count == 64 && $0.txid.allSatisfy(\.isHexDigit) }),
              inputs == nil || (Set(inputs ?? []) == Set(prepared.inputs) && inputs?.count == prepared.inputs.count)
        else { throw OnchainSendAttemptError.unresolved }
    }

    private func normalized(_ result: OnchainSendResult, candidate: String) -> OnchainSendResult {
        switch result {
        case let .accepted(txid) where txid == candidate: return result
        case let .rejected(txid, _) where txid == candidate: return result
        case let .unknown(txid) where txid == candidate: return result
        default: return .unknown(txid: candidate)
        }
    }

    private func winningResult(attemptId: UUID) throws -> OnchainSendResult? {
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
        requestId: OnchainSendRequestID?,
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
            sparkFunding: isSparkFunding ? true : nil
        )
        try store.save([attempt])
        knownAttempt = attempt
        return attempt.id
    }

    func record(_ result: OnchainSendResult, attemptId: UUID) throws {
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
        // Before the backup drops the attempt, whose proof would no longer go up without it.
        try LegacyPaykitWalletBackup.settleProof(of: attempt, in: legacyPaykit)
        attempt.localFollowupComplete = true
        try store.save([attempt])
        knownAttempt = attempt
    }

    func resumeAcceptedOrdinarySend(walletId: String, observedTxid: String? = nil,
                                    pendingContext: OnchainSendPendingContext? = nil) async throws -> OnchainSendLocalResolution?
    {
        guard ordinaryFollowupInProgress == nil, var attempt = try currentAttempt(), attempt.walletId == walletId,
              attempt.requestId == nil, attempt.orderId == nil, let txid = attempt.txid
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
        attempt = try await winningFollowupAttempt(attempt)
        let activity = try await localFollowup.save(attempt)
        try acknowledgeLocalFollowup(txid: txid)
        let resolution = OnchainSendLocalResolution(
            attemptId: attempt.id, walletId: walletId, txid: txid, amountSats: activity.value, contact: activity.contact, activity: activity,
            isSparkFunding: attempt.isSparkFunding
        )
        Self.localResolutionSubject.send(resolution)
        return resolution
    }

    private func winningFollowupAttempt(_ original: OnchainSendAttempt) async throws -> OnchainSendAttempt {
        guard let recovery = original.recoveryContext, var context = original.followupContext,
              let txid = original.txid else { return original }
        guard let rate = recovery.feeRate(for: txid), rate > 0 else {
            throw OnchainSendAttemptError.localFollowupNotSaved
        }
        let isOriginal = recovery.candidateTxids.first?.caseInsensitiveCompare(txid) == .orderedSame
        let retainedFee = recovery.candidateFeeSats?[txid.lowercased()] ?? (isOriginal && context.feeSats > 0 ? context.feeSats : nil)
        let observed: UInt64? = if let retainedFee {
            retainedFee
        } else {
            try await winningFee(original)
        }
        guard let fee = observed,
              !original.amountSats.addingReportingOverflow(fee).overflow,
              var attempt = try currentAttempt(), attempt.id == original.id,
              attempt.walletId == original.walletId, attempt.status == .accepted, attempt.txid == txid,
              !attempt.localFollowupComplete
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
        context.feeRate = rate
        context.feeSats = fee
        guard context != attempt.followupContext else { return attempt }
        attempt.followupContext = context
        try store.save([attempt])
        knownAttempt = attempt
        return attempt
    }

    func acceptedRequestAttempt() throws -> OnchainSendAttempt? {
        guard nativeDispatchInProgress == nil else { return nil }
        return try currentAttempt().flatMap { $0.requestId != nil && $0.status == .accepted && !$0.localFollowupComplete ? $0 : nil }
    }

    /// A Paykit v0.1 request payment the network accepted, whose request this version can no longer pay or prove. Only its
    /// sent activity is saved, so the attempt resolves and stops sending every new send to Send Pending.
    func resolveAcceptedRequestSend(context: OnchainSendPendingContext) async throws -> OnchainSendLocalResolution? {
        guard let attempt = try pendingAttempt(context: context) else { return nil }
        guard attempt.localFollowupComplete else { return try await resolveAcceptedRequest(attempt) }
        // Resolved meanwhile, such as at startup, before this screen listened: its saved activity is the outcome.
        guard nativeDispatchInProgress == nil, attempt.requestId != nil, attempt.orderId == nil, attempt.status == .accepted,
              let txid = attempt.txid
        else { return nil }
        guard let saved = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid),
              saved.txId.caseInsensitiveCompare(txid) == .orderedSame, saved.txType == .sent
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
        return OnchainSendLocalResolution(
            attemptId: attempt.id, walletId: attempt.walletId, txid: txid, amountSats: saved.value, contact: saved.contact, activity: saved
        )
    }

    /// The same at startup, once the node has started and on each observed transaction, as the v0.1 reconcile settled it:
    /// an upgraded wallet's accepted v0.1 request payment, or a Paykit savings send whose follow-up failed when it was paid,
    /// never holds back new sends or loses its sent activity.
    @discardableResult
    func resolveAcceptedRequestSend(walletId: String) async throws -> OnchainSendLocalResolution? {
        guard let attempt = try currentAttempt(), attempt.walletId == walletId else { return nil }
        return try await resolveAcceptedRequest(attempt)
    }

    private func resolveAcceptedRequest(_ original: OnchainSendAttempt) async throws -> OnchainSendLocalResolution? {
        guard nativeDispatchInProgress == nil, requestFollowupInProgress == nil, original.requestId != nil, original.orderId == nil,
              original.status == .accepted, !original.localFollowupComplete, let txid = original.txid
        else { return nil }
        requestFollowupInProgress = original.id
        defer { requestFollowupInProgress = nil }
        let attempt = try await winningFollowupAttempt(original)
        let activity = try await localFollowup.save(attempt)
        try acknowledgeLocalFollowup(txid: txid)
        let resolution = OnchainSendLocalResolution(
            attemptId: attempt.id, walletId: attempt.walletId, txid: txid, amountSats: activity.value, contact: activity.contact,
            activity: activity
        )
        Self.localResolutionSubject.send(resolution)
        return resolution
    }

    @discardableResult
    func resumeAcceptedRequestSend(requestId: OnchainSendRequestID, txid: String,
                                   onlyIfIncomplete: Bool = false) async throws -> Bool
    {
        guard nativeDispatchInProgress == nil, requestFollowupInProgress == nil,
              let attempt = try currentAttempt(), attempt.requestId == requestId, attempt.orderId == nil,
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
    /// One restore runs at a time; another caller meanwhile learns the outcome from `localResolutionPublisher`.
    private func restoreAcceptedTransfer(_ attempt: OnchainSendAttempt) async throws -> Bool {
        guard attempt.orderId != nil, let txid = attempt.txid else { return false }
        guard !attempt.localFollowupComplete else { return true }
        guard transferFollowupInProgress == nil else { return false }
        transferFollowupInProgress = attempt.id
        defer { transferFollowupInProgress = nil }
        let attempt = try await winningFollowupAttempt(attempt)
        guard let context = attempt.followupContext else {
            throw OnchainSendAttemptError.localFollowupNotSaved
        }
        try await CoreService.shared.activity.upsertPreActivityMetadata([BitkitCore.PreActivityMetadata(
            walletId: WalletScope.default, paymentId: txid, tags: context.tags, paymentHash: nil,
            txId: txid, address: attempt.address, isReceive: false, feeRate: UInt64(context.feeRate),
            isTransfer: true, channelId: nil, createdAt: context.createdAt
        )])
        guard await CoreService.shared.activity.createSentOnchainActivityFromSendResult(
                  txid: txid, address: attempt.address, amount: attempt.amountSats, fee: context.feeSats,
                  feeRate: context.feeRate, isTransfer: true,
                  feeIsExact: attempt.recoveryContext.map { $0.candidateTxids.first?.caseInsensitiveCompare(txid) != .orderedSame } ?? false
              ), let activity = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid),
              activity.txType == .sent, activity.isTransfer
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
        try acknowledgeLocalFollowup(txid: txid)
        Self.localResolutionSubject.send(OnchainSendLocalResolution(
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

    /// Records that the payment's release was approved, before its proof is removed.
    func approveRelease(_ expected: OnchainSendAttempt) throws -> OnchainSendAttempt {
        guard nativeDispatchInProgress == nil, var attempt = try currentAttempt(), attempt == expected,
              attempt.canBeAbandoned
        else { throw OnchainSendAttemptError.unresolved }
        attempt.releaseApproved = true
        try store.save([attempt])
        knownAttempt = attempt
        return attempt
    }

    /// Saves the release transaction before it is broadcast, so a later cancel can find it in the wallet.
    func recordRelease(_ expected: OnchainSendAttempt, txid: String) throws -> OnchainSendAttempt {
        guard nativeDispatchInProgress == nil, var attempt = try currentAttempt(), attempt == expected,
              attempt.canBeAbandoned, attempt.releaseApproved == true, !attempt.containsCandidate(txid)
        else { throw OnchainSendAttemptError.unresolved }
        attempt.releaseTxid = txid.lowercased()
        try store.save([attempt])
        knownAttempt = attempt
        return attempt
    }

    /// Removes a payment whose coins were spent back to the wallet, so new sends can use them.
    func abandonUnbroadcast(_ expected: OnchainSendAttempt) throws {
        guard nativeDispatchInProgress == nil, let attempt = try currentAttempt(), attempt == expected,
              attempt.canBeAbandoned
        else { throw OnchainSendAttemptError.unresolved }
        try store.save([])
        knownAttempt = nil
    }

    func clearBeforeDispatch(attemptId: UUID) throws {
        var attempts = try store.load()
        guard let index = attempts.firstIndex(where: { $0.id == attemptId && $0.status == .pending }),
              knownAttempt?.id != attemptId || knownAttempt?.status == .pending else { return }
        attempts.remove(at: index)
        try store.save(attempts)
        knownAttempt = nil
    }

    func acceptedRequestContext(requestId: OnchainSendRequestID, paymentIdentity: String? = nil) throws -> OnchainSendAttempt? {
        guard nativeDispatchInProgress == nil, let attempt = try currentAttempt(),
              attempt.requestId == requestId, attempt.status == .accepted,
              attempt.recoveryContext?.paymentIdentity == nil ||
              PubkyPublicKeyFormat.matches(attempt.recoveryContext?.paymentIdentity, paymentIdentity)
        else { return nil }
        return attempt
    }

    func acceptedTransactionId(for requestId: OnchainSendRequestID, paymentIdentity: String? = nil) throws -> String? {
        try acceptedRequestContext(requestId: requestId, paymentIdentity: paymentIdentity)?.txid
    }

    func hasAttempt(for requestId: OnchainSendRequestID) throws -> Bool {
        try currentAttempt()?.requestId == requestId
    }

    private func currentAttemptForPending() throws -> OnchainSendAttempt? {
        do { return try currentAttempt() }
        catch {
            guard let knownAttempt else { throw error }
            return knownAttempt
        }
    }

    func pendingContext(requestId: OnchainSendRequestID? = nil, txid: String? = nil) throws -> OnchainSendPendingContext? {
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

    @discardableResult
    func observeTransaction(txid: String, walletId: String, isConfirmed: Bool = false) throws -> Bool {
        guard let attempt = try currentAttempt(), attempt.walletId == walletId else { return false }
        // Received events can be queued for an original that a retained retry replaces.
        // With multiple unresolved candidates, only confirmation establishes the winner.
        if !isConfirmed, attempt.status != .accepted,
           (attempt.recoveryContext?.candidateTxids.count ?? 0) > 1
        {
            return false
        }
        return try observeConfirmedTransaction(txid: txid)
    }

    @discardableResult
    func observeConfirmedTransaction(txid: String) throws -> Bool {
        guard var attempt = try currentAttempt(),
              attempt.containsCandidate(txid),
              attempt.blocksNewSend
        else { return false }
        if attempt.status == .accepted {
            return attempt.txid?.caseInsensitiveCompare(txid) == .orderedSame
        }
        attempt.status = .accepted
        attempt.txid = attempt.storedCandidate(txid)
        knownAttempt = attempt
        try store.save([attempt])
        return true
    }
}

/// Records whether the sync a check requested has succeeded, so the check can stop waiting on it.
private actor RequestedSyncResult {
    private(set) var succeeded = false

    func markSucceeded() {
        succeeded = true
    }
}
