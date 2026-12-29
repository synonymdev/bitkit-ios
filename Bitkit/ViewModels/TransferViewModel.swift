import Combine
import LDKNode
import SwiftUI

@MainActor
class TransferViewModel: ObservableObject {
    /// Channels picked in the Advanced list of Transfer to Savings; nil transfers them all.
    @Published var selectedChannelIds: Set<String>?
    /// Whether the Advanced list of Transfer to Savings picks Spark's balance.
    @Published var isSparkSelected = true
    /// Spark's fee to withdraw its balance to savings, for the confirm screen; nil until priced.
    @Published var sparkWithdrawFeeSats: UInt64?
    @Published var isPricingSparkWithdrawal = false
    /// Spark's balance would leave less than the dust limit after its withdrawal fee, so it can't move to savings.
    @Published private(set) var isSparkWithdrawTooSmall = false
    /// While the swipe prices Spark's withdrawal again, nothing else may commit the transfer.
    @Published private(set) var isRecheckingSparkFee = false
    /// Why the last transfer's Spark withdrawal failed, so the progress screen shows it instead of success.
    @Published private(set) var sparkWithdrawError: String?
    /// The channels the confirmed Transfer to Savings closes.
    @Published private(set) var channelsToClose: [ChannelDetails] = []

    private let lightningService: LightningService
    private let transferService: TransferService
    private let sheetViewModel: SheetViewModel
    private let onBalanceRefresh: (() async -> Void)?

    /// How often and how long closing with the other side is tried again; tests shorten them.
    var retryInterval: TimeInterval = 60 // 1 min
    var giveUpInterval: TimeInterval = 30 * 60 // 30 min
    private(set) var coopCloseRetryTask: Task<Void, Never>?
    /// Raised by each retry, so the prompt of one that was replaced doesn't open any more.
    private var coopCloseRetryNumber = 0
    /// Closes a channel, by force or together with the other side; tests replace it.
    var closeChannel: @Sendable (_ channel: ChannelDetails, _ force: Bool) async throws -> Void = { channel, force in
        try await LightningService.shared.closeChannel(
            channel,
            force: force,
            forceCloseReason: force ? "User requested force close after cooperative close failed" : nil
        )
    }

    /// The wallet's channels, nil while they aren't known; tests replace it.
    var openChannels: @MainActor () -> [ChannelDetails]? = { LightningService.shared.channels }

    /// The run of the confirmed Transfer to Savings, once it began.
    private var savingsClose: Task<[ChannelDetails], Error>?
    /// Whether the committed transfer withdraws Spark's balance to savings.
    private var withdrawsSpark = false
    /// Prices Spark's withdrawal for the confirm screen; tests replace it.
    var priceSparkWithdrawal: @Sendable (String) async throws -> UInt64 = { try await SparkManager.shared.withdrawAllFeeSats(to: $0) }
    /// The address Spark's withdrawal pays: one of its own, so no contact gets it while the money is on its way, else the one
    /// Receive shows; tests replace it.
    var takeSavingsAddress: @Sendable (_ shown: String) async throws -> String = { shown in
        try await ReceiveAddressReservationStore.shared.nextSavingsAddress { shown }
    }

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

    // MARK: - Manual Channel Opening

    /// Opens a manual channel and tracks the transfer
    /// - Parameters:
    ///   - peer: The Lightning peer to open the channel with
    ///   - amountSats: The channel funding amount in satoshis
    ///   - onEvent: Closure to register an event listener (receives eventId and handler)
    ///   - removeEvent: Closure to remove an event listener (receives eventId)
    /// - Returns: Tuple containing the channel ID and optional funding transaction ID
    /// - Throws: Error if channel opening fails
    func openManualChannel(
        peer: LnPeer,
        amountSats: UInt64,
        onEvent: @escaping (String, @escaping (Event) -> Void) -> Void,
        removeEvent: @escaping (String) -> Void
    ) async throws -> (channelId: String, fundingTxId: String?) {
        // Open the channel - this returns the user channel ID
        let userChannelId = try await lightningService.openChannel(
            peer: peer,
            channelAmountSats: amountSats
        )

        Logger.info("Channel opened successfully with user channel ID: \(userChannelId)", context: "TransferViewModel")

        // Wait for the channel pending event to capture both the actual channel ID and funding tx
        let (actualChannelId, fundingTxId) = await Self.waitForChannelPendingEvent(
            userChannelId: userChannelId,
            onEvent: onEvent,
            removeEvent: removeEvent
        )

        guard let actualChannelId else {
            throw AppError(
                message: "Timeout waiting for channel pending event",
                debugMessage: "Did not receive channelPending event for userChannelId: \(userChannelId)"
            )
        }

        Logger.info(
            "Captured actual channel ID: \(actualChannelId) and fundingTxId: \(fundingTxId ?? "nil")",
            context: "TransferViewModel"
        )

        // Create transfer tracking record with the ACTUAL channel ID (not user channel ID)
        do {
            let transferId = try await transferService.createTransfer(
                type: .toSpending,
                amountSats: amountSats,
                channelId: actualChannelId,
                fundingTxId: fundingTxId
            )
            Logger.info(
                "Created transfer tracking record: \(transferId) with channelId: \(actualChannelId) fundingTxId: \(fundingTxId ?? "nil")",
                context: "TransferViewModel"
            )
        } catch {
            Logger.error("Failed to create transfer tracking record", context: error.localizedDescription)
            // Don't throw - channel is already open
        }

        return (actualChannelId, fundingTxId)
    }

    /// Waits for a channel pending event and captures both the channel ID and funding transaction ID
    /// - Parameters:
    ///   - userChannelId: The user channel ID returned from openChannel
    ///   - onEvent: Closure to register an event listener
    ///   - removeEvent: Closure to remove an event listener
    /// - Returns: Tuple with actual channel ID and funding transaction ID (both nil if timeout)
    private static func waitForChannelPendingEvent(
        userChannelId: String,
        onEvent: @escaping (String, @escaping (Event) -> Void) -> Void,
        removeEvent: @escaping (String) -> Void
    ) async -> (channelId: String?, fundingTxId: String?) {
        let channelCapture = ChannelPendingCapture()
        let eventId = "manual-channel-funding-\(userChannelId)"

        onEvent(eventId) { event in
            if case let .channelPending(
                   eventChannelId,
                   eventUserChannelId,
                   _,
                   _,
                   fundingTxo
               ) = event,
               // Match by user channel ID
               eventUserChannelId.description == userChannelId
            {
                Task {
                    await channelCapture.setChannelData(
                        channelId: eventChannelId.description,
                        fundingTxId: fundingTxo.txid.description
                    )
                    Logger.debug(
                        "Captured channel pending event: channelId=\(eventChannelId.description) userChannelId=\(userChannelId) fundingTxId=\(fundingTxo.txid.description)",
                        context: "TransferViewModel"
                    )
                }
            }
        }

        let (channelId, fundingTxId) = await waitForChannelData(
            capture: channelCapture,
            maxAttempts: 10,
            initialDelayMs: 50
        )

        removeEvent(eventId)

        return (channelId, fundingTxId)
    }

    /// Wait for channel data (channel ID and funding tx) with exponential backoff
    /// - Parameters:
    ///   - capture: The actor holding the channel data
    ///   - maxAttempts: Maximum number of polling attempts
    ///   - initialDelayMs: Initial delay in milliseconds (will be doubled each attempt)
    /// - Returns: Tuple with channel ID and funding transaction ID (both nil if timeout)
    private static func waitForChannelData(
        capture: ChannelPendingCapture,
        maxAttempts: Int,
        initialDelayMs: UInt64
    ) async -> (channelId: String?, fundingTxId: String?) {
        var delayMs = initialDelayMs

        for attempt in 1 ... maxAttempts {
            // Check if we have the channel data
            if let data = await capture.getChannelData() {
                Logger.debug(
                    "Got channel data on attempt \(attempt): channelId=\(data.channelId)",
                    context: "TransferViewModel"
                )
                return (data.channelId, data.fundingTxId)
            }

            // Don't sleep after the last attempt
            guard attempt < maxAttempts else { break }

            // Sleep with exponential backoff
            let delayNs = delayMs * 1_000_000 // Convert ms to nanoseconds
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                Logger.debug("Sleep interrupted while waiting for channel data", context: "TransferViewModel")
                break
            }

            // Exponential backoff: double the delay, max 2 seconds
            delayMs = min(delayMs * 2, 2000)
        }

        return (nil, nil)
    }

    // MARK: - Savings Transfer Methods

    /// Opens Transfer to Savings with nothing left from an earlier visit that ended before the swipe.
    func beginSavingsTransfer() {
        selectAllForSavings()
    }

    /// Back to transferring everything, the default.
    func selectAllForSavings() {
        selectedChannelIds = nil
        isSparkSelected = true
    }

    /// What the current pick moves, out of the ready channels and Spark's balance.
    func savingsSelection(readyChannelIds: [String], sparkSats: UInt64) -> SavingsSelection {
        SavingsSelection.resolve(
            readyChannelIds: readyChannelIds,
            selectedChannelIds: selectedChannelIds,
            isSparkSelected: isSparkSelected,
            sparkSats: sparkSats,
            isSparkTooSmall: isSparkWithdrawTooSmall
        )
    }

    /// Prices withdrawing Spark's `balanceSats` to Savings, once per balance, as `withdrawSparkToSavings` then sends it.
    /// `savingsAddress`, the one Receive shows, is paid only when no other can be had. Gives up after `sparkFeeTimeout`,
    /// leaving the fee unpriced.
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
        guard balanceSats > 0 else {
            sparkFeeBalanceSats = nil
            return
        }

        isPricingSparkWithdrawal = true
        let price = priceSparkWithdrawal
        let timeout = sparkFeeTimeout
        let takeAddress = takeSavingsAddress
        let taken = sparkWithdrawAddress
        sparkFeeTask = Task { [weak self] in
            let address: String = if let taken {
                taken
            } else {
                await (try? takeAddress(savingsAddress)) ?? ""
            }
            guard !Task.isCancelled else { return }
            if !address.isEmpty {
                self?.sparkWithdrawAddress = address
            }
            // Spark refuses to quote a balance that even its cheapest fee leaves as dust, which is too small, not unpriced.
            let priced = address.isEmpty ? nil : await Self.withTimeout(seconds: timeout) { () -> SparkWithdrawalPrice in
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

    /// Whether the swipe may commit: a transfer that withdraws Spark waits until its fee is shown.
    func isSparkWithdrawalPriced(withdrawsSpark: Bool) -> Bool {
        !withdrawsSpark || sparkWithdrawFeeSats != nil
    }

    /// Prices the withdrawal again at swipe time and returns the fee it approved. Throws `SparkWithdrawalFeeIncreased`
    /// after showing the higher fee, so the user swipes again for it, `SavingsCommitRefused` when Spark's balance was
    /// priced again meanwhile, and throws when it can't be priced.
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
    /// commit is refused, as when Spark's balance changed during the recheck, so the swipe resets instead of opening
    /// progress.
    func confirmSavingsSwipe(channels: [ChannelDetails], withdrawsSpark: Bool) async throws {
        var approvedSparkFeeSats: UInt64?
        if withdrawsSpark {
            approvedSparkFeeSats = try await recheckSparkWithdrawFee()
        }
        guard onTransferToSavingsConfirm(channels: channels, withdrawsSpark: withdrawsSpark, approvedSparkFeeSats: approvedSparkFeeSats) else {
            throw SavingsCommitRefused()
        }
    }

    /// Commit the transfer. A Spark withdrawal commits only at a fee shown and not being priced again, returning false
    /// otherwise, and pays at most `approvedSparkFeeSats` when the swipe rechecked one.
    @discardableResult
    func onTransferToSavingsConfirm(
        channels: [ChannelDetails],
        withdrawsSpark: Bool,
        approvedSparkFeeSats: UInt64? = nil
    ) -> Bool {
        guard !withdrawsSpark || (isSparkWithdrawalPriced(withdrawsSpark: true) && !isRecheckingSparkFee) else { return false }
        selectAllForSavings()
        channelsToClose = channels
        savingsClose = nil
        self.withdrawsSpark = withdrawsSpark
        // Spark withdraws at the fee shown now, even if the screen prices it again before the withdrawal runs.
        confirmedSparkFeeSats = withdrawsSpark ? approvedSparkFeeSats ?? sparkWithdrawFeeSats : nil
        return true
    }

    /// Whether Transfer to Savings closes channels, rather than only withdrawing Spark's balance.
    var hasChannelsToClose: Bool {
        !channelsToClose.isEmpty
    }

    /// Withdraws Spark's balance when selected, then closes the selected channels and retries those that failed. A failed
    /// withdrawal doesn't stop the closes; it is kept in `sparkWithdrawError` for the progress screen. All of it happens once
    /// for a confirmed transfer: a later call, as when the screen comes back, returns what the first one did.
    func closeSelectedChannels() async throws -> [ChannelDetails] {
        if let savingsClose {
            return try await savingsClose.value
        }
        let channels = channelsToClose
        let run = Task {
            await withdrawSelectedSpark()
            let failed = try await closeChannels(channels: channels)
            if !failed.isEmpty {
                startCoopCloseRetries(channels: failed)
            }
            return failed
        }
        savingsClose = run
        return try await run.value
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
        // Also once the call has ended, however it ended, as the node may have reported while it ran.
        WalletViewModel.forgetSatsWithoutSpark()
        defer { WalletViewModel.forgetSatsWithoutSpark() }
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
            using: lightningService,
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
    static func fundedTxid(_ result: OnchainSendResult) throws -> String {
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
                        try await self.closeChannel(channel, false)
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
        coopCloseRetryTask?.cancel()
        coopCloseRetryNumber += 1
        let number = coopCloseRetryNumber

        coopCloseRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }

            var channels = channels
            let giveUpTime = startTime.addingTimeInterval(giveUpInterval)

            while !Task.isCancelled && Date() < giveUpTime {
                Logger.info("Trying coop close...")
                do {
                    // A channel closed meanwhile needs no further try, and the open prompt keeps those it asks about.
                    channels = channels.filter { self.isOpen($0) }
                    let leftToPrompt = channels.filter { self.isInOpenPrompt($0) }
                    let channelsFailedToCoopClose = try await closeChannels(channels: channels.filter { !self.isInOpenPrompt($0) })
                    channels = leftToPrompt + channelsFailedToCoopClose

                    if channels.isEmpty {
                        Logger.info("Coop close success.")

                        // Final sync after successful closure
                        try? await transferService.syncTransferStates()
                        await onBalanceRefresh?()

                        return
                    } else {
                        Logger.info("Coop close failed: \(channels.map(\.channelId))")
                    }
                } catch {
                    Logger.error("Error during coop close retry", context: error.localizedDescription)
                }

                try? await Task.sleep(nanoseconds: UInt64(retryInterval * 1_000_000_000))
            }

            guard !Task.isCancelled else { return }

            Logger.info("Giving up on coop close.")
            await offerForceTransfer(channels: channels) { [weak self] in self?.coopCloseRetryNumber == number }
        }
    }

    private func isOpen(_ channel: ChannelDetails) -> Bool {
        openChannels()?.contains { $0.channelId == channel.channelId } ?? true
    }

    private func isInOpenPrompt(_ channel: ChannelDetails) -> Bool {
        sheetViewModel.forceTransferChannels?.contains { $0.channelId == channel.channelId } == true
    }

    /// Opens the Force Transfer prompt for those of `channels` that aren't closed, once no sheet is open. It opens only if
    /// `isCurrent` still holds then.
    func offerForceTransfer(channels: [ChannelDetails], isCurrent: @escaping () -> Bool = { true }) async {
        while sheetViewModel.activeSheetConfiguration != nil || sheetViewModel.isReplacingSheet {
            _ = await sheetViewModel.$activeSheetConfiguration.values.first { $0 == nil }
            // It animates out first.
            try? await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds))
            guard !Task.isCancelled else { return }
        }
        let channels = channels.filter { isOpen($0) }
        guard !channels.isEmpty, isCurrent() else { return }
        sheetViewModel.showSheet(.forceTransfer, data: channels)
    }

    /// Makes the transfer that `prompt` asks about, and then closes that prompt alone: another one can be open by then.
    func forceTransfer(_ prompt: ForceTransferSheetItem) async throws {
        try await forceCloseChannels(prompt.channels)
        sheetViewModel.hideSheetIfActive(presentationID: prompt.presentationID)
    }

    /// Force close those of `channels` that aren't closed, also by an earlier transfer that failed for others
    private func forceCloseChannels(_ channels: [ChannelDetails]) async throws {
        Logger.info("Force closing \(channels.count) channel(s)")

        var errors: [(channelId: String, error: Error)] = []
        var successfulChannels: [ChannelDetails] = []

        for channel in channels where isOpen(channel) {
            do {
                // Force close the channel first
                try await closeChannel(channel, true)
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

        guard !successfulChannels.isEmpty || !errors.isEmpty else {
            throw AppError(message: "No channels to force close", debugMessage: nil)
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

    /// Without a pick (`selectedChannelIds` nil) every ready channel moves. Spark moves when picked and holding a balance
    /// its withdrawal fee leaves something of, so one too small to move never holds the channels back. Its balance is 0
    /// during an emergency exit.
    static func resolve(
        readyChannelIds: [String],
        selectedChannelIds: Set<String>?,
        isSparkSelected: Bool,
        sparkSats: UInt64,
        isSparkTooSmall: Bool = false
    ) -> SavingsSelection {
        SavingsSelection(
            channelIds: readyChannelIds.filter { selectedChannelIds?.contains($0) ?? true },
            withdrawsSpark: isSparkSelected && sparkSats > 0 && !isSparkTooSmall
        )
    }
}

/// What the progress screen shows once a transfer to savings ran.
enum SavingsTransferOutcome: Equatable {
    case success
    /// Channels failed to close cooperatively and are retried.
    case channelsInterrupted
    /// Spark's withdrawal failed; `channelsMoved` when the selected channels still moved.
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

/// Actor to safely capture channel data from channel pending events
/// Ensures thread-safe access when the event callback may execute on different threads
actor ChannelPendingCapture {
    struct ChannelData {
        let channelId: String
        let fundingTxId: String
    }

    private var channelData: ChannelData?

    func setChannelData(channelId: String, fundingTxId: String) {
        channelData = ChannelData(channelId: channelId, fundingTxId: fundingTxId)
    }

    func getChannelData() -> ChannelData? {
        return channelData
    }
}

/// The first value any of several racing tasks resumes with; later ones are dropped.
final class FirstResult<T: Sendable>: @unchecked Sendable {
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
