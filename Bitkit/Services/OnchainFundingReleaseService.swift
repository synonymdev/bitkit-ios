import Foundation

/// Releases an unresolved savings send that funded a Blocktank order or a Spark exit once nothing needs it any more:
/// after a fresh sync shows that none of its transactions reached the network, it spends the original's coins back to
/// the wallet at a higher fee, so no candidate can confirm.
actor OnchainFundingReleaseService {
    static let shared = OnchainFundingReleaseService()

    private let attemptService: OnchainSendAttemptService
    private let paykitSends: PaykitRailOnchainSends
    private let sparkExit: @Sendable (OnchainSendAttempt) async -> SparkExitFundingRelease.Exit?
    private let legacyPaykit: LegacyPaykitWalletBackup.Storage
    private var isReleasing = false

    init(
        attemptService: OnchainSendAttemptService = .shared,
        paykitSends: PaykitRailOnchainSends = .shared,
        sparkExit: @escaping @Sendable (OnchainSendAttempt) async -> SparkExitFundingRelease.Exit? = {
            SparkExitFundingRelease.storedExit(for: $0)
        },
        legacyPaykit: LegacyPaykitWalletBackup.Storage = .keychain
    ) {
        self.attemptService = attemptService
        self.paykitSends = paykitSends
        self.sparkExit = sparkExit
        self.legacyPaykit = legacyPaykit
    }

    /// Whether an unresolved payment's coins may be taken back: Blocktank no longer sells channels, so an unpaid order has
    /// ended, as has a Paykit v0.1 request, which nothing can pay any more, and a payment made through Paykit may be canceled
    /// at any time; a Spark exit's funding ends once that exit no longer needs it.
    func fundingHasEnded(_ attempt: OnchainSendAttempt) async -> Bool {
        if attempt.isBlocktankFunding || attempt.requestId != nil {
            return attempt.canBeAbandoned
        }
        guard attempt.mayFundSparkExit, attempt.canBeAbandoned, let exit = await sparkExit(attempt) else { return false }
        // One whose transaction the exit adopted landed, so it never ends, even after a release was approved.
        if attempt.releaseApproved == true {
            return !SparkExitFundingRelease.isAdopted(attempt, exit: exit)
        }
        return SparkExitFundingRelease.exitNoLongerNeeds(attempt, exit: exit)
    }

    /// Whether `attempt` pays a Spark exit's funding address, current or earlier, or the exit cannot be read: Send Pending
    /// pays it again only while the exit still asks for it, and offers its release once the exit no longer does.
    func isSparkExitFunding(_ attempt: OnchainSendAttempt) async -> Bool {
        guard attempt.mayFundSparkExit else { return false }
        // An approved release is finished from here, even once the exit's record is gone.
        if attempt.releaseApproved == true {
            return true
        }
        guard let exit = await sparkExit(attempt) else { return true }
        return SparkExitFundingRelease.isExitFunding(attempt, exit: exit)
    }

    func abandonUnbroadcastOnchainPayment(
        context: OnchainSendPendingContext,
        wallet: any OnchainReleasing,
        approveRelease: (PreparedOnchainSendDispatch) async throws -> Void
    ) async throws {
        guard !isReleasing else { throw OnchainSendAbandonError.releasePending }
        isReleasing = true
        defer { isReleasing = false }
        guard var attempt = try await attemptService.pendingAttempt(context: context), attempt.canBeAbandoned
        else { throw OnchainSendAttemptError.unresolved }
        guard await fundingHasEnded(attempt) else { throw OnchainSendAbandonError.requestOpen }
        if let releaseTxid = attempt.releaseTxid, await wallet.walletKnowsTransaction(releaseTxid) {
            try await finishRelease(attempt, context: context)
            return
        }
        guard try await wallet.onchainCandidatesNeverReachedNetwork(attempt) else { throw OnchainSendAbandonError.mayStillConfirm }
        // No candidate is known, yet a coin is spent: by an earlier release or another transaction, including one whose ID a
        // restart or a restore lost.
        if try await wallet.originalCoinSpentElsewhere(attempt) {
            try await finishRelease(attemptService.approveRelease(attempt), context: context)
            return
        }
        let prepared = try await wallet.prepareRelease(attempt)
        guard OnchainSendAttemptService.releaseOutbids(prepared, attempt) else { throw OnchainSendAttemptError.retryConstruction }
        try await approveRelease(prepared)
        // Not before the user's yes: a payment whose release is approved can't be sent again.
        attempt = try await attemptService.approveRelease(attempt)
        attempt = try await attemptService.recordRelease(attempt, txid: prepared.txid)
        switch try await prepared.broadcast({}) {
        case .accepted:
            try await finishRelease(attempt, context: context)
        case .rejected:
            // A conflicting candidate may be in a mempool; keep the guard until a sync resolves it.
            throw OnchainSendAbandonError.mayStillConfirm
        case .unknown:
            throw OnchainSendAbandonError.releasePending
        }
    }

    private func finishRelease(_ attempt: OnchainSendAttempt, context: OnchainSendPendingContext) async throws {
        guard try await attemptService.pendingAttempt(context: context) == attempt else { throw OnchainSendAttemptError.unresolved }
        if let requestId = attempt.requestId {
            // A Paykit payment's lookup then waits for a confirmed spend of these coins, as until then the original can confirm.
            // Kept before the attempt goes: stopped in between, the release is only finished again, while without the
            // attempt and this the payment would stay pending for good.
            paykitSends.released(requestId: requestId, releaseTxid: attempt.releaseTxid, inputs: attempt.recoveryContext?.inputs)
        }
        try await attemptService.abandonUnbroadcast(attempt)
        do {
            try LegacyPaykitWalletBackup.retireProof(of: attempt, in: legacyPaykit)
        } catch {
            // The backup leaves out a proof whose attempt is gone, so this one only stays on the phone.
            Logger.warn("Failed to drop the proof of a released payment: \(error)", context: "OnchainFundingRelease")
        }
        Logger.info("Released funding \(attempt.txid ?? "") through \(attempt.releaseTxid ?? "")", context: "OnchainFundingRelease")
    }
}
