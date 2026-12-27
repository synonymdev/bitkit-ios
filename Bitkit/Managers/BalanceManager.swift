import BitkitCore
import Foundation
import LDKNode
import SwiftUI

/// The coins and the balance of the on-chain wallet could not be read together.
struct OnchainBalanceNotSteady: Error {}

/// Manages balance calculations including pending transfers
class BalanceManager {
    private let lightningService: LightningService
    private let onchainReader: any OnchainReader
    private let transferService: TransferService
    private let coreService: CoreService

    @AppStorage("onchainAddress") private var onchainAddress = ""

    private let defaults: UserDefaults
    private static let savedInTransferKey = "inTransferToSavings"
    private static let savedNodeSpendingKey = "nodeSpending"
    private static let savedSparkSpendingKey = "sparkSpending"

    private static let fallbackFeePercent: Double = 0.1

    init(
        lightningService: LightningService = .shared,
        onchainReader: (any OnchainReader)? = nil,
        transferService: TransferService,
        coreService: CoreService = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        self.lightningService = lightningService
        self.onchainReader = onchainReader ?? OnchainWallets.reading(node: lightningService)
        self.transferService = transferService
        self.coreService = coreService
    }

    struct SavingsState: Equatable {
        let totalSats: UInt64
        let spendableSats: UInt64
        let inTransferToSavingsSats: UInt64
    }

    /// What makes up In Transfer to Savings, as the node said it last. It is saved with the balance it belongs to: after a
    /// launch both show until the node answers, and a sweep the wallet finds meanwhile is still counted once.
    struct InTransferToSavings: Codable, Equatable {
        struct Close: Codable, Equatable {
            let transferId: String
            let channelId: String
            let amountSats: UInt64
            let sweepShares: [String: SweepShare]
        }

        struct Exit: Codable, Equatable {
            let transferId: String
            let sats: UInt64
        }

        var closes: [Close] = []
        var exits: [Exit] = []
    }

    /// A part of Spending and of In Transfer to Spending. The node's and Spark's are saved apart, each as it answered last:
    /// the one that has not answered in this launch, or cannot, shows its saved part.
    struct SpendingShare: Codable, Equatable {
        let sats: UInt64
        let toSpendingSats: UInt64

        func plus(_ other: SpendingShare) -> SpendingShare {
            .init(sats: sats + other.sats, toSpendingSats: toSpendingSats + other.toSpendingSats)
        }

        func minus(_ other: SpendingShare) -> SpendingShare {
            .init(sats: sats.saturatingSub(other.sats), toSpendingSats: toSpendingSats.saturatingSub(other.toSpendingSats))
        }
    }

    var savedNodeSpending: SpendingShare? {
        Self.savedShare(Self.savedNodeSpendingKey, in: defaults)
    }

    /// Nil until Spark answered once since the wallet was made, restored or updated.
    static func savedSparkSpending(defaults: UserDefaults = .standard) -> SpendingShare? {
        savedShare(savedSparkSpendingKey, in: defaults)
    }

    static func saveSparkSpending(_ share: SpendingShare, defaults: UserDefaults = .standard) {
        save(share, savedSparkSpendingKey, in: defaults)
    }

    private static func savedShare(_ key: String, in defaults: UserDefaults) -> SpendingShare? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(SpendingShare.self, from: $0) }
    }

    private static func save(_ share: SpendingShare, _ key: String, in defaults: UserDefaults) {
        guard savedShare(key, in: defaults) != share, let data = try? JSONEncoder().encode(share) else { return }
        defaults.set(data, forKey: key)
    }

    /// Another wallet's transfers and channels say nothing about this one.
    static func clearInTransfer(defaults: UserDefaults = .standard) {
        for key in [savedInTransferKey, savedNodeSpendingKey, savedSparkSpendingKey, "balanceInTransferToSavings", "balanceInTransferToSpending"] {
            defaults.removeObject(forKey: key)
        }
    }

    private func saveInTransfer(_ inTransfer: InTransferToSavings) {
        guard let data = try? JSONEncoder().encode(inTransfer) else { return }
        defaults.set(data, forKey: Self.savedInTransferKey)
    }

    /// Before the first save, which follows an update of the app, the open transfers stand in.
    private func savedInTransfer(activeTransfers: [Transfer]?) -> InTransferToSavings {
        if let data = defaults.data(forKey: Self.savedInTransferKey),
           let saved = try? JSONDecoder().decode(InTransferToSavings.self, from: data)
        {
            return saved
        }
        var inTransfer = InTransferToSavings()
        for transfer in activeTransfers ?? [] where transfer.type.isToSavings() {
            if transfer.type == .sparkExit {
                inTransfer.exits.append(.init(transferId: transfer.id, sats: transfer.amountSats))
            } else if let channelId = transfer.channelId {
                inTransfer.closes.append(.init(
                    transferId: transfer.id, channelId: channelId, amountSats: transfer.amountSats, sweepShares: transfer.sweepShares ?? [:]
                ))
            }
        }
        return inTransfer
    }

    /// Savings from the on-chain wallet alone, by the rule of `deriveBalanceState`: a sweep the wallet holds is counted
    /// once. For the closes and their sweeps it takes what the node said last. Nil when the wallet cannot be read.
    /// - Parameter exitInTransfer: as in `deriveBalanceState`.
    func deriveSavings(exitInTransfer: (transferId: String, sats: UInt64)? = nil) async -> SavingsState? {
        let activeTransfers = try? transferService.getActiveTransfers()
        let inTransfer = savedInTransfer(activeTransfers: activeTransfers)
        var reading = await onchainReader.balanceReading()
        if inTransfer.closes.contains(where: { !$0.sweepShares.isEmpty }) {
            reading = await onchainReader.balanceReadingWithOutputs()
        }
        guard let reading, let onchain = reading.onchain else { return nil }

        var inTransferSats: UInt64 = 0
        var held: [HeldTransfer] = []
        for close in inTransfer.closes {
            // Settled after the last save, as when the app died between the two
            if let activeTransfers, !activeTransfers.contains(where: { $0.id == close.transferId }) {
                continue
            }
            if await coreService.activity.hasOnchainActivityForChannel(channelId: close.channelId) {
                continue
            }
            inTransferSats += close.amountSats
            held.append(HeldTransfer(
                channelId: close.channelId,
                amountSats: close.amountSats,
                heldSweeps: Self.heldSweeps(
                    channelId: close.channelId, pendingSweeps: [], earlierTxids: Set(close.sweepShares.keys), outputs: reading.outputs
                ),
                savedShares: close.sweepShares
            ))
        }
        if let activeTransfers {
            // An exit can begin and end while the node is stopped. It knows best what it still brings
            for transfer in activeTransfers where transfer.type == .sparkExit {
                let saved = inTransfer.exits.first { $0.transferId == transfer.id }?.sats
                inTransferSats += exitInTransfer?.transferId == transfer.id
                    ? Self.sparkExitInTransferSats(transfer, exitInTransfer: exitInTransfer) : saved ?? transfer.amountSats
            }
        } else {
            inTransferSats += inTransfer.exits.reduce(0) { $0 + $1.sats }
        }
        return SavingsState(
            totalSats: onchain.totalSats.minusOrZero(Self.heldSweepsDeduction(transfers: held, pendingSweeps: [])),
            spendableSats: onchain.spendableSats,
            inTransferToSavingsSats: inTransferSats
        )
    }

    /// Derives the complete balance state including pending transfers
    /// - Returns: BalanceState with all balance calculations
    /// - Throws: Error if balance retrieval fails
    /// - Parameter exitInTransfer: the running Spark exit's transfer and what it still brings to savings, counted in
    ///   place of that transfer's fixed amount.
    /// - Parameter shownSavingsSats: what is shown as Savings, kept while the on-chain wallet cannot be read.
    func deriveBalanceState(
        exitInTransfer: (transferId: String, sats: UInt64)? = nil, shownSavingsSats: UInt64 = 0
    ) async throws -> BalanceState {
        guard let reading = await onchainReader.balanceReading(), var balanceDetails = reading.node else {
            throw AppError(message: "Balance details unavailable", debugMessage: "LightningService.balances is nil")
        }
        var onchain = reading.onchain
        var outputs = reading.outputs
        let channels = await MainActor.run { lightningService.channels } ?? []
        let activeTransfers = try transferService.getActiveTransfers()

        // A sweep, current or saved on its transfer, is matched against the wallet's spendable outputs, read together
        // with the balances.
        let hasSweepTxid = balanceDetails.pendingBalancesFromChannelClosures.contains { Self.sweepTxid(of: $0) != nil }
            || activeTransfers.contains { $0.sweepShares?.isEmpty == false }
        if hasSweepTxid {
            // Without its coins the wallet's balance may count a sweep that is in transfer too
            let snapshot = await onchainReader.balanceReadingWithOutputs()
            // The wallet can be read, and its balance changed at every try: the numbers shown stay together until the next
            // refresh. Taking the closes without Savings could leave a sweep out of both
            guard onchain == nil || snapshot?.onchain != nil else { throw OnchainBalanceNotSteady() }
            (balanceDetails, onchain, outputs) = (snapshot?.node ?? balanceDetails, snapshot?.onchain, snapshot?.outputs ?? [])
        }

        let pendingChannelsSats = await getPendingChannelsSats(
            transfers: activeTransfers,
            channels: channels,
            balances: balanceDetails
        )

        let (lightningToSubtract, onchainToSubtract, pendingCloseAmount, inTransfer) = await getCloseTransferAmounts(
            transfers: activeTransfers,
            balanceDetails: balanceDetails,
            outputs: outputs,
            exitInTransfer: exitInTransfer
        )

        // Detect orphan closed channels: channels with lightning balance that are no longer
        // in the channels list and don't have a Transfer record yet. This handles the race
        // condition where the channel closes but Transfer hasn't been created yet.
        let orphanClosedChannelBalance = getOrphanClosedChannelBalance(
            transfers: activeTransfers,
            channels: channels,
            balances: balanceDetails
        )

        let toSavingsAmount = pendingCloseAmount
        let toSpendingAmount = pendingChannelsSats

        saveInTransfer(inTransfer)

        // The number shown has had its sweeps taken out
        let totalOnchainSats = onchain.map { $0.totalSats.minusOrZero(onchainToSubtract) } ?? shownSavingsSats
        let totalLightningSats = balanceDetails.totalLightningBalanceSats
            .minusOrZero(pendingChannelsSats)
            .minusOrZero(lightningToSubtract)
            .minusOrZero(orphanClosedChannelBalance)

        Self.save(SpendingShare(sats: totalLightningSats, toSpendingSats: toSpendingAmount), Self.savedNodeSpendingKey, in: defaults)

        let maxSendLightningSats = calculateMaxSendLightning(channels: channels)

        let balanceState = BalanceState(
            totalOnchainSats: totalOnchainSats,
            totalLightningSats: totalLightningSats,
            maxSendLightningSats: maxSendLightningSats,
            balanceInTransferToSavings: toSavingsAmount,
            balanceInTransferToSpending: toSpendingAmount
        )

        Logger.debug(
            "Active transfers: \(activeTransfers.count)"
        )
        Logger.debug(
            "Balances read: onchain=\(onchain.map { String($0.totalSats) } ?? "unknown") lightning=\(balanceDetails.totalLightningBalanceSats)"
        )
        Logger.debug(
            "Balances in state: onchain=\(totalOnchainSats) lightning=\(totalLightningSats) toSavings=\(toSavingsAmount) toSpending=\(toSpendingAmount) lnSubtract=\(lightningToSubtract)"
        )

        return balanceState
    }

    // MARK: - Private Helper Methods

    /// Calculates the total balance in pending (not yet usable) channels no Blocktank order funded, which only older versions opened.
    private func getPendingChannelsSats(
        transfers: [Transfer],
        channels: [ChannelDetails],
        balances: BalanceDetails
    ) async -> UInt64 {
        var amount: UInt64 = 0
        let pendingTransfers = transfers.filter { $0.type.isToSpending() && $0.lspOrderId == nil }

        Logger.debug("Checking \(pendingTransfers.count) pending transfers to spending")
        Logger.debug("Available channels: \(channels.count), Lightning balances: \(balances.lightningBalances.count)")

        for transfer in pendingTransfers {
            guard let channelId = transfer.channelId else {
                Logger.debug("Transfer \(transfer.id) has no resolvable channelId")
                continue
            }

            Logger.debug("Looking for channel: \(channelId)")

            guard let channel = channels.first(where: { $0.channelId.description == channelId }) else {
                Logger.debug("Channel \(channelId) not found in channels list for transfer: \(transfer.id)")
                continue
            }

            // Count balance if channel exists but is not yet usable
            // isUsable checks both that the channel is ready AND that it can actually be used
            if !channel.isUsable {
                let channelBalance = balances.lightningBalances.first { balance in
                    balance.channelIdString == channelId
                }
                let balanceAmount = channelBalance?.amountSats ?? 0
                Logger.debug(
                    "Pending channel transfer: id=\(transfer.id) channelId=\(channelId) isUsable=\(channel.isUsable) isReady=\(channel.isChannelReady) balance=\(balanceAmount)"
                )
                amount += balanceAmount
            } else {
                Logger
                    .debug("Channel \(channelId) is usable, not counting as pending (isUsable=\(channel.isUsable) isReady=\(channel.isChannelReady))")
            }
        }

        return amount
    }

    /// Calculates amounts for channel close transfers.
    /// - Returns: lightningToSubtract (always subtract from display), pendingAmount (add to total only if on-chain hasn't arrived),
    ///   inTransfer (what pendingAmount is made of, with every sweep known of the closes)
    private func getCloseTransferAmounts(
        transfers: [Transfer],
        balanceDetails: BalanceDetails,
        outputs: [OnchainUtxo],
        exitInTransfer: (transferId: String, sats: UInt64)? = nil
    ) async -> (lightningToSubtract: UInt64, onchainToSubtract: UInt64, pendingAmount: UInt64, inTransfer: InTransferToSavings) {
        var lightningToSubtract: UInt64 = 0
        var pendingAmount: UInt64 = 0
        var heldTransfers: [HeldTransfer] = []
        var inTransfer = InTransferToSavings()
        let pendingSweeps = balanceDetails.pendingBalancesFromChannelClosures

        for transfer in transfers.filter({ $0.type.isToSavings() }) {
            // A Spark exit has no channel: it is in transfer until its sweep confirms and the exit settles it.
            if transfer.type == .sparkExit {
                let sats = Self.sparkExitInTransferSats(transfer, exitInTransfer: exitInTransfer)
                pendingAmount += sats
                inTransfer.exits.append(.init(transferId: transfer.id, sats: sats))
                continue
            }
            guard let channelId = transfer.channelId else { continue }

            let balanceFromLdk = balanceDetails.lightningBalances
                .first { $0.channelIdString == channelId }?.amountSats

            if let amount = balanceFromLdk {
                lightningToSubtract += amount
            } else {
                Logger.debug(
                    "Close transfer \(transfer.id): channel \(channelId) not in lightningBalances, not subtracting from lightning"
                )
            }

            if await coreService.activity.hasOnchainActivityForChannel(channelId: channelId) {
                continue
            }

            // The transfer stays in transfer at its amount until its activity syncs. Once the wallet holds one of the
            // channel's sweeps, Savings includes its output too: take that output out of Savings so it counts once, but
            // never more than the transfer adds to In Transfer, so sats it does not count stay in Savings.
            pendingAmount += transfer.amountSats
            let heldSweeps = Self.heldSweeps(
                channelId: channelId,
                pendingSweeps: pendingSweeps,
                earlierTxids: Set((transfer.sweepShares ?? [:]).keys),
                outputs: outputs
            )
            let sweepShares = (transfer.sweepShares ?? [:]).merging(
                Self.sweepShares(channelId: channelId, pendingSweeps: pendingSweeps), uniquingKeysWith: { _, current in current }
            )
            heldTransfers.append(HeldTransfer(
                channelId: channelId, amountSats: transfer.amountSats, heldSweeps: heldSweeps, savedShares: sweepShares
            ))
            inTransfer.closes.append(.init(
                transferId: transfer.id, channelId: channelId, amountSats: transfer.amountSats, sweepShares: sweepShares
            ))
        }

        let onchainToSubtract = Self.heldSweepsDeduction(transfers: heldTransfers, pendingSweeps: pendingSweeps)
        return (lightningToSubtract, onchainToSubtract, pendingAmount, inTransfer)
    }

    struct HeldTransfer {
        let channelId: String
        let amountSats: UInt64
        let heldSweeps: [(txid: String, sats: UInt64)]
        var savedShares: [String: SweepShare] = [:]
    }

    /// What the in-transfer closes' held sweeps take out of Savings: each channel's share of each sweep once, never more
    /// than its transfer adds to In Transfer.
    static func heldSweepsDeduction(transfers: [HeldTransfer], pendingSweeps: [PendingSweepBalance]) -> UInt64 {
        var countedShares = Set<String>()

        return transfers.reduce(0) { deduction, transfer in
            let sharesSats = transfer.heldSweeps.reduce(UInt64(0)) { sum, sweep in
                // Two transfers can track one channel, such as a local close and the peer's force close.
                guard countedShares.insert("\(transfer.channelId):\(sweep.txid)").inserted,
                      let share = channelShareSats(
                          channelId: transfer.channelId,
                          sweep: sweep,
                          pendingSweeps: pendingSweeps,
                          savedShares: transfer.savedShares
                      )
                else { return sum }
                return sum + share
            }
            return deduction + min(sharesSats, transfer.amountSats)
        }
    }

    /// The channel's sweep transactions, current or earlier, whose outputs the on-chain wallet holds, confirmed or in the
    /// mempool, with what each paid the wallet.
    static func heldSweeps(
        channelId: String,
        pendingSweeps: [PendingSweepBalance],
        earlierTxids: Set<String> = [],
        outputs: [OnchainUtxo]
    ) -> [(txid: String, sats: UInt64)] {
        let txids = Set(sweepShares(channelId: channelId, pendingSweeps: pendingSweeps).keys).union(earlierTxids)

        return txids.sorted().compactMap { txid in
            let held = outputs.filter { $0.outpoint.txid.lowercased() == txid }
            guard !held.isEmpty else { return nil }
            return (txid, held.reduce(0) { $0 + $1.valueSats })
        }
    }

    /// The part of a held sweep's output that pays this channel, by what LDK reports each channel sweeps in it, so a sweep
    /// shared with a channel whose activity already synced takes only this channel's part out of Savings. Once LDK no
    /// longer reports the sweep, the part saved on the transfer counts; nil when neither has it.
    static func channelShareSats(
        channelId: String,
        sweep: (txid: String, sats: UInt64),
        pendingSweeps: [PendingSweepBalance],
        savedShares: [String: SweepShare] = [:]
    ) -> UInt64? {
        guard let share = sweepShares(channelId: channelId, pendingSweeps: pendingSweeps)[sweep.txid] ?? savedShares[sweep.txid],
              share.totalSats > 0
        else { return nil }
        return UInt64((Double(sweep.sats) * Double(share.channelSats) / Double(share.totalSats)).rounded())
    }

    /// The channel's sweeps LDK reports, by lowercased txid, with what the channel and all channels sweep in each.
    static func sweepShares(channelId: String, pendingSweeps: [PendingSweepBalance]) -> [String: SweepShare] {
        var channelSats: [String: UInt64] = [:]
        var totalSats: [String: UInt64] = [:]
        for sweep in pendingSweeps {
            guard let txid = sweepTxid(of: sweep)?.lowercased() else { continue }
            totalSats[txid, default: 0] += sweepAmountSats(of: sweep)
            if sweepChannelId(of: sweep) == channelId {
                channelSats[txid, default: 0] += sweepAmountSats(of: sweep)
            }
        }
        return channelSats.reduce(into: [:]) { shares, entry in
            shares[entry.key] = SweepShare(channelSats: entry.value, totalSats: totalSats[entry.key] ?? entry.value)
        }
    }

    /// Every sweep the app knows, by lowercased txid, with a channel it pays. The ones kept on the transfers are there
    /// without the node, which reports the current ones.
    static func sweepChannels(transfers: [Transfer], pendingSweeps: [PendingSweepBalance]) -> [String: String] {
        var channels: [String: String] = [:]
        for transfer in transfers {
            guard let channelId = transfer.channelId else { continue }
            for txid in (transfer.sweepShares ?? [:]).keys where channels[txid.lowercased()] == nil {
                channels[txid.lowercased()] = channelId
            }
        }
        for sweep in pendingSweeps {
            guard let txid = sweepTxid(of: sweep)?.lowercased(), channels[txid] == nil else { continue }
            channels[txid] = sweepChannelId(of: sweep)?.description
        }
        return channels
    }

    private static func sweepChannelId(of sweep: PendingSweepBalance) -> ChannelId? {
        switch sweep {
        case let .pendingBroadcast(channelId, _): channelId
        case let .broadcastAwaitingConfirmation(channelId, _, _, _): channelId
        case let .awaitingThresholdConfirmations(channelId, _, _, _, _): channelId
        }
    }

    private static func sweepAmountSats(of sweep: PendingSweepBalance) -> UInt64 {
        switch sweep {
        case let .pendingBroadcast(_, amountSatoshis): amountSatoshis
        case let .broadcastAwaitingConfirmation(_, _, _, amountSatoshis): amountSatoshis
        case let .awaitingThresholdConfirmations(_, _, _, _, amountSatoshis): amountSatoshis
        }
    }

    private static func sweepTxid(of sweep: PendingSweepBalance) -> String? {
        switch sweep {
        case .pendingBroadcast: nil
        case let .broadcastAwaitingConfirmation(_, _, latestSpendingTxid, _): latestSpendingTxid
        case let .awaitingThresholdConfirmations(_, latestSpendingTxid, _, _, _): latestSpendingTxid
        }
    }

    /// The running exit's own transfer counts what it still brings to savings; any other exit transfer its amount.
    static func sparkExitInTransferSats(_ transfer: Transfer, exitInTransfer: (transferId: String, sats: UInt64)?) -> UInt64 {
        guard let exitInTransfer, exitInTransfer.transferId == transfer.id else { return transfer.amountSats }
        return exitInTransfer.sats
    }

    /// Detects "orphan" closed channels - channels that have lightning balance in LDK
    /// but are no longer in the channels list and don't have a Transfer record yet.
    private func getOrphanClosedChannelBalance(
        transfers: [Transfer],
        channels: [ChannelDetails],
        balances: BalanceDetails
    ) -> UInt64 {
        // Get all channelIds from current channels and active transfers
        let activeChannelIds = Set(channels.map(\.channelId.description))
        let transferChannelIds = Set(transfers.compactMap(\.channelId))

        var orphanBalance: UInt64 = 0

        for lightningBalance in balances.lightningBalances {
            let channelId = lightningBalance.channelIdString

            // If this channel is not in active channels AND not tracked by a Transfer,
            // it's a closed channel that hasn't had its Transfer record created yet
            let isInActiveChannels = activeChannelIds.contains(channelId)
            let hasTransferRecord = transferChannelIds.contains(channelId)

            if !isInActiveChannels && !hasTransferRecord {
                Logger.debug(
                    "Found orphan closed channel balance: channelId=\(channelId) amount=\(lightningBalance.amountSats)",
                    context: "BalanceManager"
                )
                orphanBalance += lightningBalance.amountSats
            }
        }

        return orphanBalance
    }

    /// Calculates maximum sendable Lightning amount (outbound capacity)
    private func calculateMaxSendLightning(channels: [ChannelDetails]) -> UInt64 {
        return channels
            .filter(\.isUsable)
            .map(\.nextOutboundHtlcLimitMsat)
            .reduce(0, +) / 1000 // Convert from msat to sat
    }
}

// MARK: - UInt64 Extension

private extension UInt64 {
    /// Subtracts value, returning 0 if result would be negative
    func minusOrZero(_ value: UInt64) -> UInt64 {
        return self >= value ? self - value : 0
    }
}
