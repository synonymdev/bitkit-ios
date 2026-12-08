import BitkitCore
import Foundation
import LDKNode
import SwiftUI

/// View model for loading channel details and finding their linked Blocktank orders
@MainActor
class ChannelDetailsViewModel: ObservableObject {
    static let shared = ChannelDetailsViewModel()

    @Published var foundChannel: ChannelDisplayable? = nil
    @Published var linkedOrder: IBtOrder? = nil
    @Published var isLoading = false
    @Published var error: Error? = nil

    private let coreService: CoreService

    /// Private initializer for the singleton instance
    private init(coreService: CoreService = .shared) {
        self.coreService = coreService
    }

    // MARK: - Display values

    /// Whether `linkedOrder` confidently belongs to `foundChannel`, i.e. it was matched by a
    /// channel-unique key (funding transaction, user channel id, or short channel id) rather than
    /// the loose counterparty-pubkey fallback in `findLinkedOrder`. Only then is it safe to borrow
    /// the order's short channel id, which could otherwise belong to another channel the user has
    /// open with the same LSP.
    private var isLinkedOrderConfident: Bool {
        guard let order = linkedOrder, let channel = foundChannel else { return false }

        if let fundingTxid = channel.displayedFundingTxoTxid, !fundingTxid.isEmpty,
           order.channel?.fundingTx.id == fundingTxid
        {
            return true
        }

        if let openChannel = channel as? ChannelDetails {
            if order.id == openChannel.userChannelId {
                return true
            }
            if let scid = openChannel.shortChannelId, order.channel?.shortChannelId == String(scid) {
                return true
            }
        }

        return false
    }

    /// Funding outpoint for display, taken from the channel's own LDK or stored values.
    /// A single source so the funding txid and channel point always agree.
    private var fundingOutpoint: (txid: String, vout: UInt64)? {
        guard let txid = foundChannel?.displayedFundingTxoTxid, !txid.isEmpty,
              let vout = foundChannel?.fundingTxoVout
        else {
            return nil
        }
        return (txid, UInt64(vout))
    }

    /// Funding transaction id (`funding_txid`) for display.
    var displayFundingTxid: String? {
        fundingOutpoint?.txid
    }

    /// Funding outpoint (`funding_txid:vout`) for display.
    var displayChannelPoint: String? {
        guard let outpoint = fundingOutpoint else { return nil }
        return "\(outpoint.txid):\(outpoint.vout)"
    }

    /// Short channel id for display, formatted as `block x tx x output`. Uses the channel's own
    /// scid (open channels) and, for closed channels (which are not stored with one), the scid from
    /// a confidently linked Blocktank order. Hidden otherwise rather than showing a guessed value.
    var displayShortChannelId: String? {
        let linkedOrderScid = isLinkedOrderConfident ? linkedOrder?.channel?.shortChannelId : nil
        return resolveDisplayShortChannelId(channelScid: foundChannel?.shortChannelIdValue, linkedOrderScid: linkedOrderScid)
    }

    /// Find a channel by ID, checking open channels, pending channels, then closed channels. An old transfer from a
    /// Blocktank order links to the order id, so an id no channel has opens the channel at that order's funding output.
    func findChannel(channelId: String, wallet: WalletViewModel) async {
        // Clear any previously found channel and order to avoid returning stale data
        foundChannel = nil
        linkedOrder = nil
        isLoading = true
        error = nil

        guard !channelId.isEmpty else {
            isLoading = false
            return
        }

        // First check the wallet channels, ready or not
        if let channels = wallet.channels,
           let openChannel = channels.first(where: { $0.channelId.description == channelId })
        {
            foundChannel = openChannel
            linkedOrder = await findLinkedOrder(for: openChannel)
            isLoading = false
            return
        }

        // Load closed channels if not found in open or pending channels
        do {
            let closedChannels = try await coreService.activity.closedChannels()
            if let closedChannel = closedChannels.first(where: { $0.channelId == channelId }) {
                foundChannel = closedChannel
                linkedOrder = await findLinkedOrder(for: closedChannel)
            } else if let order = try? await coreService.blocktank.orders(orderIds: [channelId]).first(where: { $0.id == channelId }),
                      let orderChannel = Self.orderChannel(for: order, open: wallet.channels ?? [], closed: closedChannels)
            {
                foundChannel = orderChannel
                linkedOrder = order
            } else {
                foundChannel = nil
                linkedOrder = nil
            }
        } catch {
            Logger.warn("Failed to load closed channels: \(error)")
            self.error = error
            foundChannel = nil
            linkedOrder = nil
        }

        isLoading = false
    }

    /// The channel funded at a Blocktank order's funding output, open channels first
    nonisolated static func orderChannel(for order: IBtOrder, open: [ChannelDisplayable], closed: [ChannelDisplayable]) -> ChannelDisplayable? {
        guard let fundingTx = order.channel?.fundingTx, !fundingTx.id.isEmpty else { return nil }
        let isOrderOutput = { (channel: ChannelDisplayable) in
            channel.displayedFundingTxoTxid == fundingTx.id && channel.fundingTxoVout.map(UInt64.init) == fundingTx.vout
        }
        return open.first(where: isOrderOutput) ?? closed.first(where: isOrderOutput)
    }

    /// Find the linked Blocktank order for a channel (works for both open and closed channels)
    func findLinkedOrder(for channel: ChannelDisplayable) async -> IBtOrder? {
        guard let orders = try? await coreService.blocktank.orders() else { return nil }

        // For open channels, try matching by userChannelId first (which is set to order.id for Blocktank orders)
        if let openChannel = channel as? ChannelDetails {
            if let order = orders.first(where: { $0.id == openChannel.userChannelId }) {
                return order
            }

            // Match by short channel ID (only available for open channels)
            if let shortChannelId = openChannel.shortChannelId {
                let shortChannelIdString = String(shortChannelId)
                if let order = orders.first(where: { order in
                    order.channel?.shortChannelId == shortChannelIdString
                }) {
                    return order
                }
            }
        }

        // Match by funding transaction (works for both open and closed channels)
        if let fundingTxId = channel.displayedFundingTxoTxid, let order = orders.first(where: { order in
            order.channel?.fundingTx.id == fundingTxId
        }) {
            return order
        }

        // Match by counterparty node ID (less reliable, could match multiple)
        let counterpartyNodeIdString = channel.counterpartyNodeIdString
        if let order = orders.first(where: { order in
            guard let orderChannel = order.channel else { return false }
            return orderChannel.clientNodePubkey == counterpartyNodeIdString ||
                orderChannel.lspNodePubkey == counterpartyNodeIdString
        }) {
            return order
        }

        return nil
    }

    /// Channels that are not ready yet
    func pendingConnections(wallet: WalletViewModel) -> [ChannelDetails] {
        wallet.channels?.filter { !$0.isChannelReady } ?? []
    }
}
