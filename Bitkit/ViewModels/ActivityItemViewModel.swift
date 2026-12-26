import BitkitCore
import Combine
import LDKNode
import SwiftUI

@MainActor
class ActivityItemViewModel: ObservableObject {
    private let coreService: CoreService = .shared
    private var activitiesChangedCancellable: AnyCancellable?

    @Published private(set) var activity: Activity
    @Published private(set) var tags: [String] = []
    @Published private(set) var activityId: String
    /// The Blocktank order that paid for a transfer's channel, whose fees the activity shows.
    @Published private(set) var linkedOrder: IBtOrder?

    init(item: Activity) {
        activity = item
        activityId = {
            switch item {
            case let .lightning(activity):
                return activity.id
            case let .onchain(activity):
                return activity.id
            }
        }()

        activitiesChangedCancellable = coreService.activity.activitiesChangedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { [weak self] in
                    await self?.refreshActivity()
                }
            }

        Task {
            await loadTags()
        }
    }

    func loadTags() async {
        do {
            tags = try await coreService.activity.tags(forActivity: activityId, walletId: activity.walletId)
        } catch {
            Logger.error(error, context: "Failed to load tags for activity \(activityId)")
            tags = []
        }
    }

    func removeTag(_ tag: String) async {
        do {
            try await coreService.activity.dropTags(fromActivity: activityId, [tag], walletId: activity.walletId)
            await loadTags() // Reload tags after removal
        } catch {
            Logger.error(error, context: "Failed to remove tag \(tag) from activity \(activityId)")
        }
    }

    func refreshActivity() async {
        do {
            if let updatedActivity = try await coreService.activity.getActivity(id: activityId, walletId: activity.walletId) {
                activity = updatedActivity
            } else {
                // Activity not found by ID - it might have been replaced by RBF
                // Try to find a replacement activity by txId for onchain activities
                if case let .onchain(onchainActivity) = activity {
                    Logger.debug("Activity \(activityId) not found, looking for RBF replacement", context: "ActivityItemViewModel.refreshActivity")

                    // Try multiple times with delay to allow sync to complete
                    for attempt in 1 ... 3 {
                        Logger.debug("Attempt \(attempt) to find RBF replacement", context: "ActivityItemViewModel.refreshActivity")

                        // Get all recent activities to find potential replacement. A hardware row can
                        // now disappear when its transaction drops out of a watcher snapshot, so the
                        // lookup has to stay in the activity's own wallet.
                        let recentActivities = try await coreService.activity.get(
                            filter: .onchain,
                            limit: 50,
                            walletId: activity.walletId
                        )

                        // Look for a boosted transaction that could be our replacement
                        for recentActivity in recentActivities {
                            if case let .onchain(recentOnchain) = recentActivity,
                               // Check if this is a boosted transaction with same value and type
                               recentOnchain.isBoosted &&
                               recentOnchain.txType == onchainActivity.txType &&
                               recentOnchain.value == onchainActivity.value &&
                               recentOnchain.timestamp >= onchainActivity.timestamp
                            {
                                Logger.info(
                                    "Found RBF replacement activity: \(recentOnchain.id)",
                                    context: "ActivityItemViewModel.refreshActivity"
                                )
                                activity = recentActivity
                                activityId = recentOnchain.id
                                await loadTags()
                                return
                            }
                        }

                        // If not found and not the last attempt, wait and try again
                        if attempt < 3 {
                            Logger.debug(
                                "RBF replacement not found on attempt \(attempt), waiting 2 seconds",
                                context: "ActivityItemViewModel.refreshActivity"
                            )
                            try await Task.sleep(nanoseconds: 2_000_000_000) // 2 second delay
                        }
                    }
                    Logger.warn(
                        "No RBF replacement found for activity \(activityId) after 3 attempts",
                        context: "ActivityItemViewModel.refreshActivity"
                    )
                }
            }
        } catch {
            Logger.error(error, context: "Failed to refresh activity \(activityId)")
        }
    }

    /// Finds the order behind a transfer's channel, open or closed.
    func loadLinkedOrder(channelId: String, openChannels: [ChannelDetails]) async {
        guard let orders = try? await coreService.blocktank.orders(), !orders.isEmpty else { return }
        if let channel = openChannels.first(where: { $0.channelId == channelId }) {
            linkedOrder = Self.linkedOrder(for: channel, orders: orders)
            return
        }
        do {
            let closedChannels = try await coreService.activity.closedChannels()
            linkedOrder = closedChannels.first { $0.channelId == channelId }.flatMap { Self.linkedOrder(for: $0, orders: orders) }
        } catch {
            Logger.warn("Failed to load closed channels: \(error)", context: "ActivityItemViewModel")
        }
    }

    /// Blocktank opens a channel with the order's id as its user channel id.
    nonisolated static func linkedOrder(for channel: ChannelDetails, orders: [IBtOrder]) -> IBtOrder? {
        orders.first { $0.id == channel.userChannelId }
            ?? channel.shortChannelId.flatMap { scid in orders.first { $0.channel?.shortChannelId == String(scid) } }
            ?? linkedOrder(fundingTxid: channel.fundingTxo?.txid, counterpartyNodeId: channel.counterpartyNodeId, orders: orders)
    }

    nonisolated static func linkedOrder(for channel: ClosedChannelDetails, orders: [IBtOrder]) -> IBtOrder? {
        linkedOrder(fundingTxid: channel.fundingTxoTxid, counterpartyNodeId: channel.counterpartyNodeId, orders: orders)
    }

    private nonisolated static func linkedOrder(fundingTxid: String?, counterpartyNodeId: String, orders: [IBtOrder]) -> IBtOrder? {
        orders.first { $0.channel != nil && $0.channel?.fundingTx.id == fundingTxid }
            ?? orders.first { [$0.channel?.clientNodePubkey, $0.channel?.lspNodePubkey].contains(counterpartyNodeId) }
    }

    var feeAmount: UInt64? {
        Self.feeAmount(activity: activity, linkedOrder: linkedOrder)
    }

    nonisolated static func feeAmount(activity: Activity, linkedOrder: IBtOrder?) -> UInt64? {
        switch activity {
        case let .lightning(lightningActivity):
            return lightningActivity.fee
        case let .onchain(onchainActivity):
            let isTransferToSpending = onchainActivity.isTransfer && onchainActivity.txType == .sent

            if isTransferToSpending, let order = linkedOrder {
                return order.serviceFeeSat + order.networkFeeSat
            }

            return onchainActivity.fee
        }
    }
}
