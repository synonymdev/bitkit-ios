import Combine
import LDKNode
import SwiftUI

@MainActor
class TransferViewModel: ObservableObject {
    /// Spark's fee to withdraw its balance to savings, for the confirm screen; nil until priced.
    @Published var sparkWithdrawFeeSats: UInt64?
    @Published var isPricingSparkWithdrawal = false
    /// Spark's balance would leave less than the dust limit after its withdrawal fee, so it can't move to savings.
    @Published private(set) var isSparkWithdrawTooSmall = false
    /// Spark's withdrawal fee could not be priced, so open channels can move without Spark's balance.
    @Published private(set) var hasSparkQuoteFailed = false
    /// While the swipe prices Spark's withdrawal again, nothing else may commit the transfer.
    @Published private(set) var isRecheckingSparkFee = false
    /// The transfer to savings that runs since its commit, or its result until a screen showed it; nil for none.
    @Published private(set) var savingsProgress: SavingsTransferProgress?
    /// Why the last transfer's Spark withdrawal failed, so the progress screen shows it instead of success.
    @Published private(set) var sparkWithdrawError: String?
    @Published var channelsToClose: [ChannelDetails] = []

    private let lightningService: LightningService
    private let transferService: TransferService
    private let sheetViewModel: SheetViewModel
    private let onBalanceRefresh: (() async -> Void)?

    /// Whether the user sees the progress screen now, so it shows the result; the app reads it from the navigation.
    var isSavingsProgressVisible: @MainActor () -> Bool = { true }
    /// Told once, as the transfer ends, with why it failed.
    var onSavingsFailure: ((String) -> Void)?

    private let retryInterval: TimeInterval = 60 // 1 min
    private let giveUpInterval: TimeInterval = 30 * 60 // 30 min
    private var coopCloseRetryTask: Task<Void, Never>?

    /// Whether the committed transfer withdraws Spark's balance to savings.
    private var withdrawsSpark = false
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

    init(
        lightningService: LightningService = .shared,
        transferService: TransferService,
        sheetViewModel: SheetViewModel,
        onBalanceRefresh: (() async -> Void)? = nil
    ) {
        self.lightningService = lightningService
        self.transferService = transferService
        self.sheetViewModel = sheetViewModel
        self.onBalanceRefresh = onBalanceRefresh
    }

    /// Convenience initializer for testing and previews. Leave `transferDefaults` nil to persist through
    /// `TransferStorage.shared`, whose change notifications drive backups; tests pass an isolated suite
    /// so mock transfers never reach the app's own store.
    convenience init(
        lightningService: LightningService = .shared,
        sheetViewModel: SheetViewModel = SheetViewModel(),
        transferDefaults: UserDefaults? = nil
    ) {
        let transferService = TransferService(
            storage: transferDefaults.map { TransferStorage(defaults: $0) } ?? .shared,
            lightningService: lightningService
        )
        self.init(
            lightningService: lightningService,
            transferService: transferService,
            sheetViewModel: sheetViewModel
        )
    }

    // MARK: - Savings Transfer Methods

    /// What Transfer to Savings moves: every ready channel and Spark's balance, or the channels alone until Spark's
    /// withdrawal is priced.
    func savingsSelection(readyChannelIds: [String], sparkSats: UInt64) -> SavingsSelection {
        SavingsSelection.resolve(
            readyChannelIds: readyChannelIds,
            sparkSats: sparkSats,
            isSparkTooSmall: isSparkWithdrawTooSmall,
            isSparkPriced: sparkWithdrawFeeSats != nil
        )
    }

    var isSavingsTransferRunning: Bool {
        savingsProgress == .running
    }

    /// What the confirm screen shows, and whether it can be swiped, as Spark is priced now.
    func savingsConfirmState(readyChannelIds: [String], channelsSats: UInt64, sparkSats: UInt64) -> SavingsConfirmState {
        SavingsConfirmState(
            selection: savingsSelection(readyChannelIds: readyChannelIds, sparkSats: sparkSats),
            channelsSats: channelsSats,
            sparkSats: sparkSats,
            sparkFeeSats: sparkWithdrawFeeSats,
            isPricingSpark: isPricingSparkWithdrawal,
            hasSparkQuoteFailed: hasSparkQuoteFailed,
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
        hasSparkQuoteFailed = false
        isPricingSparkWithdrawal = false
        if sparkWithdrawAddress == nil, !savingsAddress.isEmpty {
            sparkWithdrawAddress = savingsAddress
        }
        guard balanceSats > 0, let address = sparkWithdrawAddress else {
            sparkFeeBalanceSats = nil
            hasSparkQuoteFailed = balanceSats > 0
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
                hasSparkQuoteFailed = true
                Logger.warn("Spark withdrawal fee not priced within \(timeout)s or failed", context: "TransferViewModel")
            }
        }
    }

    /// Whether the swipe may commit: a transfer that withdraws Spark waits until its fee is shown.
    func isSparkWithdrawalPriced(withdrawsSpark: Bool) -> Bool {
        !withdrawsSpark || sparkWithdrawFeeSats != nil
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
            hasSparkQuoteFailed = true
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

    /// The swipe: prices a Spark withdrawal again, then commits the transfer. Throws `SavingsCommitRefused` when the
    /// commit is refused, as while another transfer runs or its result was not shown yet, or when Spark's balance changed
    /// during the recheck, so the swipe resets instead of opening progress.
    func confirmSavingsSwipe(channels: [ChannelDetails], withdrawsSpark: Bool) async throws {
        guard savingsProgress == nil else { throw SavingsCommitRefused() }
        var approvedSparkFeeSats: UInt64?
        if withdrawsSpark {
            approvedSparkFeeSats = try await recheckSparkWithdrawFee()
        }
        guard onTransferToSavingsConfirm(channels: channels, withdrawsSpark: withdrawsSpark, approvedSparkFeeSats: approvedSparkFeeSats) else {
            throw SavingsCommitRefused()
        }
    }

    /// Commits and starts the transfer, unless one still runs or its result was not shown yet. A Spark withdrawal commits
    /// only at a fee shown and not being priced again, returning false otherwise, and pays at most `approvedSparkFeeSats`
    /// when the swipe rechecked one.
    @discardableResult
    func onTransferToSavingsConfirm(
        channels: [ChannelDetails],
        withdrawsSpark: Bool,
        approvedSparkFeeSats: UInt64? = nil
    ) -> Bool {
        guard savingsProgress == nil,
              !withdrawsSpark || (isSparkWithdrawalPriced(withdrawsSpark: true) && !isRecheckingSparkFee)
        else { return false }
        savingsProgress = .running
        channelsToClose = channels
        self.withdrawsSpark = withdrawsSpark
        // Spark withdraws at the fee shown now, even if the screen prices it again before the withdrawal runs.
        confirmedSparkFeeSats = withdrawsSpark ? approvedSparkFeeSats ?? sparkWithdrawFeeSats : nil
        Task { await runSavingsTransfer(channels: channels) }
        return true
    }

    /// Withdraws Spark's balance when it moves, then closes the channels, and sets the result. A failed withdrawal doesn't
    /// stop the closes; it is kept in `sparkWithdrawError` for the progress screen. Runs apart from the screens, so leaving
    /// them neither stops nor repeats it.
    private func runSavingsTransfer(channels: [ChannelDetails]) async {
        if !channels.isEmpty {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        await withdrawSelectedSpark()
        var failedChannels = channels
        do {
            failedChannels = try await closeChannels(channels: channels)
        } catch {
            Logger.error("Failed to close channels: \(error)", context: "TransferViewModel")
        }
        let outcome = SavingsTransferOutcome.resolve(
            sparkFailed: sparkWithdrawError != nil,
            movedChannels: !channels.isEmpty,
            channelsFailedToClose: !failedChannels.isEmpty
        )
        savingsProgress = .ended(outcome)
        if let message = failureMessage(for: outcome) {
            onSavingsFailure?(message)
        }
        if !failedChannels.isEmpty {
            startCoopCloseRetries(channels: failedChannels)
        }
    }

    /// Why Spark's balance didn't move, and that the closes are retried unless the visible progress screen says so.
    private func failureMessage(for outcome: SavingsTransferOutcome) -> String? {
        let interrupted = outcome == .channelsInterrupted && !isSavingsProgressVisible()
            ? DisplayAutoSize.stripAccentTags(from: t("lightning__savings_interrupted__text"))
            : nil
        let messages = [interrupted, sparkWithdrawError].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    /// Whether a result waits and the user sees the progress screen. Turns true as the transfer ends in view, and as the
    /// menu closes over one that ended under it.
    var canShowSavingsResult: Bool {
        guard case .ended = savingsProgress else { return false }
        return isSavingsProgressVisible()
    }

    /// The transfer's result for the progress screen to show, once: afterwards Transfer to Savings opens for another one.
    /// A screen that is being left or covered gets nil, so the result stays for the next visit.
    func takeSavingsResult() -> SavingsTransferOutcome? {
        guard canShowSavingsResult, case let .ended(outcome) = savingsProgress else { return nil }
        savingsProgress = nil
        return outcome
    }

    private func withdrawSelectedSpark() async {
        sparkWithdrawError = nil
        guard withdrawsSpark else { return }
        do {
            try await withdrawSparkToSavings()
        } catch {
            Logger.error("Failed to withdraw Spark to savings: \(error)", context: "TransferViewModel")
            sparkWithdrawError = SparkErrorCopy.message(for: error, fallback: t("lightning__savings_spark_failed__text"))
        }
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
        let result = try await attempts.send(
            using: LdkOnchainBackend.shared,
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
        _ = try? await attempts.resumeAcceptedOrdinarySend(walletId: walletId, observedTxid: txid)
        await SparkFundingRecovery.handOff(txid: txid, amountSats: amountSats)
        Logger.info("Funded Spark wallet with \(amountSats) sats in \(txid)", context: "TransferViewModel")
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

    func closeChannels(channels: [ChannelDetails]) async throws -> [ChannelDetails] {
        var failedChannels: [ChannelDetails] = []
        var successfulChannels: [ChannelDetails] = []

        // Close channels in parallel and track which ones succeeded
        try await withThrowingTaskGroup(of: ChannelDetails?.self) { group in
            for channel in channels {
                group.addTask {
                    do {
                        Logger.info("Closing channel: \(channel.channelId)")
                        try await self.lightningService.closeChannel(channel)
                        return nil
                    } catch {
                        Logger.error("Error closing channel: \(channel.channelId)", context: error.localizedDescription)
                        return channel
                    }
                }
            }

            for try await result in group {
                if let failedChannel = result {
                    failedChannels.append(failedChannel)
                }
            }
        }

        // Determine which channels closed successfully
        successfulChannels = channels.filter { channel in
            !failedChannels.contains { $0.channelId == channel.channelId }
        }

        // Create transfer tracking records only for successfully closed channels
        for channel in successfulChannels {
            do {
                let transferId = try await transferService.createTransfer(
                    type: .toSavings,
                    amountSats: channel.amountOnClose,
                    channelId: channel.channelId.description
                )
                Logger.info("Created transfer tracking record for channel closure: \(transferId)", context: "TransferViewModel")
            } catch {
                Logger.error("Failed to create transfer tracking record for channel: \(channel.channelId)", context: error.localizedDescription)
                // Don't fail the entire operation - the channel is already closed
            }
        }

        // Sync transfer states after attempting closures
        try? await transferService.syncTransferStates()

        await onBalanceRefresh?()

        return failedChannels
    }

    func startCoopCloseRetries(channels: [ChannelDetails], startTime: Date = Date()) {
        channelsToClose = channels
        coopCloseRetryTask?.cancel()

        coopCloseRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }

            let giveUpTime = startTime.addingTimeInterval(giveUpInterval)

            while !Task.isCancelled && Date() < giveUpTime {
                Logger.info("Trying coop close...")
                do {
                    let channelsFailedToCoopClose = try await closeChannels(channels: channelsToClose)

                    if channelsFailedToCoopClose.isEmpty {
                        channelsToClose = []
                        Logger.info("Coop close success.")

                        // Final sync after successful closure
                        try? await transferService.syncTransferStates()
                        await onBalanceRefresh?()

                        return
                    } else {
                        channelsToClose = channelsFailedToCoopClose
                        Logger.info("Coop close failed: \(channelsFailedToCoopClose.map(\.channelId))")
                    }
                } catch {
                    Logger.error("Error during coop close retry", context: error.localizedDescription)
                }

                try? await Task.sleep(nanoseconds: UInt64(retryInterval * 1_000_000_000))
            }

            Logger.info("Giving up on coop close.")
            sheetViewModel.showSheet(.forceTransfer)
        }
    }

    /// Force close all channels that failed to cooperatively close
    func forceCloseChannel() async throws {
        guard !channelsToClose.isEmpty else {
            Logger.warn("No channels to force close")
            return
        }

        let channels = channelsToClose
        Logger.info("Force closing \(channels.count) channel(s)")

        var errors: [(channelId: String, error: Error)] = []
        var successfulChannels: [ChannelDetails] = []

        for channel in channels {
            do {
                // Force close the channel first
                try await lightningService.closeChannel(
                    channel,
                    force: true,
                    forceCloseReason: "User requested force close after cooperative close failed"
                )
                Logger.info("Successfully initiated force close for channel: \(channel.channelId)")
                successfulChannels.append(channel)

                // Only create transfer tracking record if force close succeeded
                do {
                    let transferId = try await transferService.createTransfer(
                        type: .toSavings,
                        amountSats: channel.amountOnClose,
                        channelId: channel.channelId.description
                    )
                    Logger.info("Created transfer tracking record for force channel closure: \(transferId)", context: "TransferViewModel")
                } catch {
                    Logger.error(
                        "Failed to create transfer tracking record for force-closed channel: \(channel.channelId)",
                        context: error.localizedDescription
                    )
                    // Don't fail the entire operation - the channel is already force-closed
                }
            } catch {
                Logger.error("Failed to force close channel: \(channel.channelId)", context: error.localizedDescription)
                errors.append((channelId: channel.channelId, error: error))
            }
        }

        channelsToClose.removeAll { channel in
            successfulChannels.contains { $0.channelId == channel.channelId }
        }

        try? await transferService.syncTransferStates()

        await onBalanceRefresh?()

        // If any errors occurred, throw an aggregated error
        if !errors.isEmpty {
            let errorMessages = errors.map { "\($0.channelId): \($0.error.localizedDescription)" }.joined(separator: ", ")
            throw AppError(
                message: "Failed to force close \(errors.count) of \(errors.count + successfulChannels.count) channel(s)",
                debugMessage: errorMessages
            )
        }
    }
}

/// What Transfer to Savings moves: the channels to close and whether Spark's balance is withdrawn.
struct SavingsSelection: Equatable {
    let channelIds: [String]
    let withdrawsSpark: Bool

    var isEmpty: Bool {
        channelIds.isEmpty && !withdrawsSpark
    }

    /// The channels move without the balance Spark holds.
    func leavesSpark(sparkSats: UInt64) -> Bool {
        sparkSats > 0 && !withdrawsSpark && !channelIds.isEmpty
    }

    /// Every ready channel moves. Spark moves when it holds a balance its withdrawal fee leaves something of, so one too
    /// small to move, or whose fee is not priced, never holds the channels back. Its balance is 0 during an emergency
    /// exit.
    static func resolve(
        readyChannelIds: [String],
        sparkSats: UInt64,
        isSparkTooSmall: Bool = false,
        isSparkPriced: Bool
    ) -> SavingsSelection {
        let staysOnSpark = isSparkTooSmall || !isSparkPriced && !readyChannelIds.isEmpty
        return SavingsSelection(
            channelIds: readyChannelIds,
            withdrawsSpark: sparkSats > 0 && !staysOnSpark
        )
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
    let selection: SavingsSelection
    let channelsSats: UInt64
    let sparkSats: UInt64
    let sparkFeeSats: UInt64?
    let isPricingSpark: Bool
    let hasSparkQuoteFailed: Bool
    let isSparkTooSmall: Bool

    var headlineSats: UInt64 {
        channelsSats + movedSparkSats
    }

    var movedSparkSats: UInt64 {
        selection.withdrawsSpark ? sparkSats : 0
    }

    /// Only a transfer that includes Spark waits for its fee.
    var isSwipeLoading: Bool {
        selection.withdrawsSpark && isPricingSpark
    }

    var canSwipe: Bool {
        !selection.isEmpty && (!selection.withdrawsSpark || sparkFeeSats != nil)
    }

    /// A swipe under way when Spark joins or leaves the transfer starts over, so it approves what is shown.
    var swipeId: Bool {
        selection.withdrawsSpark
    }

    var showsSparkFee: Bool {
        selection.withdrawsSpark && (sparkFeeSats != nil || isPricingSpark)
    }

    var showsSparkFeeError: Bool {
        guard sparkSats > 0, !showsSparkFee else { return false }
        return selection.withdrawsSpark || hasSparkQuoteFailed || selection.isEmpty && isSparkTooSmall
    }

    /// Why Spark's balance stays while the channels move, or nil when it moves or there is none.
    var sparkStaysKey: String? {
        guard selection.leavesSpark(sparkSats: sparkSats) else { return nil }
        return hasSparkQuoteFailed || isSparkTooSmall ? "lightning__savings_spark_failed__text" : "lightning__savings_confirm__spark_pending"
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
    /// Channels failed to close cooperatively and are retried.
    case channelsInterrupted
    /// Spark's withdrawal failed; `channelsMoved` when the channels still moved.
    case sparkFailed(channelsMoved: Bool)

    static func resolve(sparkFailed: Bool, movedChannels: Bool, channelsFailedToClose: Bool) -> SavingsTransferOutcome {
        if channelsFailedToClose {
            return .channelsInterrupted
        }
        if sparkFailed {
            return .sparkFailed(channelsMoved: movedChannels)
        }
        return .success
    }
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
