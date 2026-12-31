import Combine
import SwiftUI

@MainActor
class TransferViewModel: ObservableObject {
    /// Spark's fee to withdraw its balance to savings, for the confirm screen; nil until priced.
    @Published var sparkWithdrawFeeSats: UInt64?
    @Published var isPricingSparkWithdrawal = false
    /// Spark's balance would leave less than the dust limit after its withdrawal fee, so it can't move to savings.
    @Published private(set) var isSparkWithdrawTooSmall = false
    /// While the swipe prices Spark's withdrawal again, nothing else may commit the transfer.
    @Published private(set) var isRecheckingSparkFee = false
    /// The transfer to savings that runs since its commit, or its result until a screen showed it; nil for none.
    @Published private(set) var savingsProgress: SavingsTransferProgress?
    /// Why the last transfer's Spark withdrawal failed, so the progress screen shows it instead of success.
    @Published private(set) var sparkWithdrawError: String?

    private let lightningService: LightningService
    private let onBalanceRefresh: (() async -> Void)?

    /// Whether the progress screen is open.
    var isSavingsProgressOpen = false
    /// Told once, as the transfer ends, with why it failed.
    var onSavingsFailure: ((String) -> Void)?

    /// Prices Spark's withdrawal for the confirm screen; tests replace it.
    var priceSparkWithdrawal: @Sendable (String) async throws -> UInt64 = { try await SparkManager.shared.withdrawAllFeeSats(to: $0) }
    var sparkBalanceSats: @MainActor () -> UInt64 = { SparkManager.shared.balanceSats }
    /// Sends Spark's balance to the address, refusing above the shown fee; tests replace it.
    var withdrawSpark: @MainActor (String, UInt64) async throws -> Void = { try await SparkManager.shared.withdrawAll(to: $0, maxFeeSats: $1) }
    /// Whether Spark reads Savings' chain, so its withdrawal reaches Savings; tests replace it.
    var sparkReadsSavingsChain: @MainActor () -> Bool = { SparkManager.shared.readsSavingsChain }

    /// How long the confirm screen waits for Spark's withdrawal fee before offering to retry; a full-balance quote can
    /// take minutes.
    var sparkFeeTimeout: TimeInterval = 180
    private var sparkFeeTask: Task<Void, Never>?
    /// The Spark balance the fee was priced for, so it is priced once per balance.
    private var sparkFeeBalanceSats: UInt64?
    /// Counts each pricing of a new Spark balance, so a swipe's recheck can tell the fee shown changed under it.
    private var sparkFeeGeneration = 0
    /// The Spark withdrawal fee shown when the transfer was confirmed, the most `withdrawSparkToSavings` pays.
    private var confirmedSparkFeeSats: UInt64?
    /// One Savings address for Spark's withdrawal, priced on the confirm screen and then paid to, so the withdrawal
    /// reuses the quote the fee came from.
    private var sparkWithdrawAddress: String?

    init(lightningService: LightningService = .shared, onBalanceRefresh: (() async -> Void)? = nil) {
        self.lightningService = lightningService
        self.onBalanceRefresh = onBalanceRefresh
    }

    // MARK: - Savings Transfer Methods

    var isSavingsTransferRunning: Bool {
        savingsProgress == .running
    }

    /// What the confirm screen shows, and whether it can be swiped, as Spark is priced now.
    func savingsConfirmState(sparkSats: UInt64) -> SavingsConfirmState {
        SavingsConfirmState(
            sparkSats: sparkSats,
            sparkFeeSats: sparkWithdrawFeeSats,
            isPricingSpark: isPricingSparkWithdrawal,
            isSparkTooSmall: isSparkWithdrawTooSmall
        )
    }

    /// Prices withdrawing Spark's `balanceSats` to `savingsAddress`, once per balance, as `withdrawSparkToSavings`
    /// then sends it. Gives up after `sparkFeeTimeout`, leaving the fee unpriced.
    func loadSparkWithdrawFee(balanceSats: UInt64, savingsAddress: String) {
        let isPriced = sparkFeeTask != nil || sparkWithdrawFeeSats != nil
        if balanceSats == sparkFeeBalanceSats, isPriced {
            return
        }
        sparkFeeTask?.cancel()
        sparkFeeTask = nil
        sparkFeeGeneration += 1
        sparkFeeBalanceSats = balanceSats
        sparkWithdrawFeeSats = nil
        isSparkWithdrawTooSmall = false
        isPricingSparkWithdrawal = false
        if sparkWithdrawAddress == nil, !savingsAddress.isEmpty {
            sparkWithdrawAddress = savingsAddress
        }
        guard balanceSats > 0, let address = sparkWithdrawAddress else {
            sparkFeeBalanceSats = nil
            return
        }

        isPricingSparkWithdrawal = true
        let price = priceSparkWithdrawal
        let timeout = sparkFeeTimeout
        sparkFeeTask = Task { [weak self] in
            // Spark refuses to quote a balance that even its cheapest fee leaves as dust, which is too small, not unpriced.
            let priced = await Self.withTimeout(seconds: timeout) { () -> SparkWithdrawalPrice in
                do {
                    return try await .fee(price(address))
                } catch where SparkManager.isBelowMinimum(error) {
                    return .belowMinimum
                }
            }
            guard let self, !Task.isCancelled else { return }
            sparkFeeTask = nil
            isPricingSparkWithdrawal = false
            let fee: UInt64? = if case let .fee(sats) = priced {
                sats
            } else {
                nil
            }
            if priced == .belowMinimum {
                isSparkWithdrawTooSmall = true
                sparkFeeBalanceSats = nil
            } else if let fee, balanceSats < fee + UInt64(Env.dustLimit) {
                isSparkWithdrawTooSmall = true
                sparkFeeBalanceSats = nil
            } else if let fee {
                sparkWithdrawFeeSats = fee
            } else {
                sparkFeeBalanceSats = nil
                Logger.warn("Spark withdrawal fee not priced within \(timeout)s or failed", context: "TransferViewModel")
            }
        }
    }

    /// Prices the withdrawal again at swipe time and returns the fee it approved. Throws `SparkWithdrawalFeeIncreased`
    /// after showing the higher fee, so the user swipes again for it, `SavingsCommitRefused` when Spark's balance was
    /// priced again meanwhile. When it can't be priced it drops the fee shown, as a failed first quote does, and throws.
    @discardableResult
    func recheckSparkWithdrawFee() async throws -> UInt64 {
        guard let shownFeeSats = sparkWithdrawFeeSats, let address = sparkWithdrawAddress else {
            throw AppError(message: "lightning__spending_confirm__error_quote", debugMessage: "Spark withdrawal not priced")
        }
        let generation = sparkFeeGeneration
        let price = priceSparkWithdrawal
        isRecheckingSparkFee = true
        defer { isRecheckingSparkFee = false }
        guard let feeSats = await Self.withTimeout(seconds: sparkFeeTimeout, { try await price(address) }) else {
            guard sparkFeeGeneration == generation else { throw SavingsCommitRefused() }
            sparkWithdrawFeeSats = nil
            sparkFeeBalanceSats = nil
            throw AppError(message: "lightning__spending_confirm__error_quote", debugMessage: "Spark withdrawal re-quote failed")
        }
        guard sparkFeeGeneration == generation else { throw SavingsCommitRefused() }
        do {
            try SparkManager.checkWithdrawalFee(feeSats, shownFeeSats: shownFeeSats)
        } catch {
            sparkWithdrawFeeSats = feeSats
            throw error
        }
        return shownFeeSats
    }

    /// The result of `operation`, or nil when it throws, takes longer than `seconds` or the caller is cancelled. Returns
    /// at the deadline even while `operation` ignores cancellation, as the Breez SDK calls do.
    private nonisolated static func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async -> T? {
        let result = FirstResult<T?>()
        let work = Task {
            do {
                try await result.resume(operation())
            } catch {
                Logger.error("Failed to price the Spark withdrawal", context: error.localizedDescription)
                result.resume(nil)
            }
        }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            result.resume(nil)
        }
        defer {
            work.cancel()
            deadline.cancel()
        }
        return await withTaskCancellationHandler {
            await result.value()
        } onCancel: {
            result.resume(nil)
        }
    }

    /// The swipe: prices the withdrawal again, then commits the transfer. Throws `SavingsCommitRefused` when the commit is
    /// refused, as while another transfer runs or its result was not shown yet, or when Spark's balance changed during the
    /// recheck, so the swipe resets instead of opening progress.
    func confirmSavingsSwipe() async throws {
        guard savingsProgress == nil else { throw SavingsCommitRefused() }
        let approvedSparkFeeSats = try await recheckSparkWithdrawFee()
        guard onTransferToSavingsConfirm(approvedSparkFeeSats: approvedSparkFeeSats) else {
            throw SavingsCommitRefused()
        }
    }

    /// Commits and starts the withdrawal, unless one still runs or its result was not shown yet. It commits only at a fee
    /// shown and not being priced again, returning false otherwise, and pays at most `approvedSparkFeeSats` when the swipe
    /// rechecked one.
    @discardableResult
    func onTransferToSavingsConfirm(approvedSparkFeeSats: UInt64? = nil) -> Bool {
        guard savingsProgress == nil, let shownFeeSats = sparkWithdrawFeeSats, !isRecheckingSparkFee else { return false }
        savingsProgress = .running
        // Progress opens next, and shows how the transfer ends.
        isSavingsProgressOpen = true
        // Spark withdraws at the fee shown now, even if the screen prices it again before the withdrawal runs.
        confirmedSparkFeeSats = approvedSparkFeeSats ?? shownFeeSats
        Task { await runSavingsTransfer() }
        return true
    }

    /// Withdraws Spark's balance and sets the result. Runs apart from the screens, so leaving them neither stops nor
    /// repeats it.
    private func runSavingsTransfer() async {
        sparkWithdrawError = nil
        do {
            try await withdrawSparkToSavings()
        } catch {
            Logger.error("Failed to withdraw Spark to savings: \(error)", context: "TransferViewModel")
            sparkWithdrawError = SparkErrorCopy.message(for: error, fallback: t("lightning__savings_spark_failed__text"))
        }
        await onBalanceRefresh?()
        savingsProgress = .ended(sparkWithdrawError == nil ? .success : .sparkFailed)
        if let sparkWithdrawError {
            onSavingsFailure?(sparkWithdrawError)
        }
    }

    /// The transfer's result for the progress screen to show, once: afterwards Transfer to Savings opens for another one.
    func takeSavingsResult() -> SavingsTransferOutcome? {
        guard case let .ended(outcome) = savingsProgress else { return nil }
        savingsProgress = nil
        return outcome
    }

    private func withdrawSparkToSavings() async throws {
        sparkFeeTask?.cancel()
        sparkFeeTask = nil
        isPricingSparkWithdrawal = false
        guard sparkBalanceSats() > 0, !SparkManager.shared.isExiting else { return }
        guard let confirmedFeeSats = confirmedSparkFeeSats, let address = sparkWithdrawAddress else {
            throw AppError(message: "lightning__spending_confirm__error_quote", debugMessage: "Spark withdrawal not priced")
        }
        // On regtest Spark may read another chain than Savings, where Savings' address would take Spark's funds.
        guard sparkReadsSavingsChain() else { throw SparkReadsAnotherChain() }
        try await withdrawSpark(address, confirmedFeeSats)
        sparkWithdrawAddress = nil
        sparkFeeBalanceSats = nil
        sparkWithdrawFeeSats = nil
    }

    // MARK: - Spark Funding

    /// Sends `amountSats` of savings to the Spark deposit address and returns its txid. Spark claims the deposit
    /// early when the provider offers it within the accepted fee, otherwise after 3 confirmations.
    func fundSpark(address: String, amountSats: UInt64, satsPerVbyte: UInt32, txFee: UInt64, isMaxAmount: Bool) async throws -> String {
        let walletId = OnchainSendAttemptService.walletId(index: lightningService.currentWalletIndex)
        let attempts = OnchainSendAttemptService.shared
        let generation = SparkManager.shared.walletGeneration
        let result = try await attempts.send(
            using: OnchainWallets.sending,
            address: address,
            amountSats: amountSats,
            satsPerVbyte: satsPerVbyte,
            utxosToSpend: nil,
            isMaxAmount: isMaxAmount,
            followupContext: OnchainSendFollowupContext(
                feeSats: txFee,
                feeRate: satsPerVbyte,
                tags: [],
                contact: nil,
                createdAt: UInt64(Date().timeIntervalSince1970)
            ),
            isSparkFunding: true
        )
        let txid = try Self.fundedTxid(result)
        let resolution = try? await attempts.resumeAcceptedOrdinarySend(walletId: walletId, observedTxid: txid)
        // The caller follows the claim, which would keep the deposit too
        guard await SparkFundingRecovery.handOff(txid: txid, amountSats: resolution?.amountSats ?? amountSats, generation: generation)
        else { throw CancellationError() }
        Logger.info("Funded Spark wallet with \(amountSats) sats", context: "TransferViewModel")
        await onBalanceRefresh?()
        return txid
    }

    /// The txid of an accepted funding. A rejected or unknown one is kept and broadcast again, so it is unresolved, not
    /// failed, and is never swiped a second time.
    static func fundedTxid(_ result: OnchainSendOutcome) throws -> String {
        switch result {
        case let .accepted(txid):
            return txid
        case let .rejected(txid, reason):
            throw SparkFundingUnresolved(txid: txid, rejectionReason: reason)
        case let .unknown(txid):
            throw SparkFundingUnresolved(txid: txid)
        }
    }
}

/// The confirm screen's swipe. Once it is accepted the screen keeps what it showed, so a quote or a balance that lands
/// before progress opens changes nothing.
@MainActor
@Observable
final class SavingsConfirmSwipe {
    private(set) var acceptedState: SavingsConfirmState?
    /// Counts the thaws, so each gets a swipe button that starts over.
    private(set) var visit = 0

    func shown(_ current: SavingsConfirmState) -> SavingsConfirmState {
        acceptedState ?? current
    }

    /// Commits the transfer `shown`, then always opens its progress. A refused commit leaves the screen live.
    func accept(_ shown: SavingsConfirmState, commit: () async throws -> Void, openProgress: () -> Void) async throws {
        try await commit()
        acceptedState = shown
        try? await Task.sleep(nanoseconds: 300_000_000)
        openProgress()
    }

    /// Makes the screen live again for another transfer, once the accepted one ended and its result was shown.
    func thaw(hasTransfer: Bool) {
        guard acceptedState != nil, !hasTransfer else { return }
        acceptedState = nil
        visit += 1
    }
}

/// One moment of the Transfer to Savings confirm screen.
struct SavingsConfirmState: Equatable {
    let sparkSats: UInt64
    let sparkFeeSats: UInt64?
    let isPricingSpark: Bool
    let isSparkTooSmall: Bool

    /// Spark moves when it holds a balance its withdrawal fee leaves something of. Its balance is 0 during an emergency
    /// exit.
    var withdrawsSpark: Bool {
        sparkSats > 0 && !isSparkTooSmall
    }

    var headlineSats: UInt64 {
        withdrawsSpark ? sparkSats : 0
    }

    var isSwipeLoading: Bool {
        withdrawsSpark && isPricingSpark
    }

    var canSwipe: Bool {
        withdrawsSpark && sparkFeeSats != nil
    }

    var showsSparkFee: Bool {
        withdrawsSpark && (sparkFeeSats != nil || isPricingSpark)
    }

    var showsSparkFeeError: Bool {
        sparkSats > 0 && !showsSparkFee
    }
}

/// A transfer to savings since its commit.
enum SavingsTransferProgress: Equatable {
    case running
    case ended(SavingsTransferOutcome)
}

/// What the progress screen shows once a transfer to savings ran.
enum SavingsTransferOutcome: Equatable {
    case success
    case sparkFailed
}

/// The swipe's commit was refused, as Spark's withdrawal fee is being priced again; nothing was committed.
struct SavingsCommitRefused: Error {}

/// The first value any of several racing tasks resumes with; later ones are dropped.
private final class FirstResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: T?
    private var isResolved = false
    private var continuation: CheckedContinuation<T, Never>?

    func resume(_ value: T) {
        lock.lock()
        guard !isResolved else { return lock.unlock() }
        isResolved = true
        let waiting = continuation
        continuation = nil
        if waiting == nil {
            result = value
        }
        lock.unlock()
        waiting?.resume(returning: value)
    }

    func value() async -> T {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isResolved, let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

/// A Spark withdrawal's fee, or Spark's refusal to quote a balance below its minimum.
private enum SparkWithdrawalPrice: Equatable {
    case fee(UInt64)
    case belowMinimum
}

/// A Spark funding the network rejected or whose broadcast outcome is unknown. It is kept and broadcast again, so it is
/// never sent a second time.
struct SparkFundingUnresolved: Error {
    let txid: String
    var rejectionReason: String?
}

/// Spark reads another chain than Savings, so a withdrawal to Savings would never arrive.
private struct SparkReadsAnotherChain: Error {}
