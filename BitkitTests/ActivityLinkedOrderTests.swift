@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

final class ActivityLinkedOrderTests: XCTestCase {
    private let lspNodeId = "03e7156ae33b0a208d0744199163177e909e80176e55d97a2f221ede0f934dd9ad"

    func testAnOpenChannelTakesTheOrderItWasOpenedFor() {
        let orders = [order(id: "other", fundingTxid: "other"), order(id: "123abc", fundingTxid: "unrelated")]

        XCTAssertEqual(ActivityItemViewModel.linkedOrder(for: ChannelDetails.mock(), orders: orders)?.id, "123abc")
    }

    func testAnOpenChannelFallsBackToItsShortChannelId() {
        let orders = [order(id: "other", fundingTxid: "other"), order(id: "match", fundingTxid: "unrelated", shortChannelId: "123456789")]

        XCTAssertEqual(ActivityItemViewModel.linkedOrder(for: ChannelDetails.mock(), orders: orders)?.id, "match")
    }

    func testAClosedChannelTakesTheOrderOfItsFundingBeforeOneOfTheSameNode() {
        let orders = [order(id: "same-node", fundingTxid: "other"), order(id: "match", fundingTxid: "funding")]

        XCTAssertEqual(ActivityItemViewModel.linkedOrder(for: closedChannel(fundingTxid: "funding"), orders: orders)?.id, "match")
        XCTAssertEqual(ActivityItemViewModel.linkedOrder(for: closedChannel(fundingTxid: "unknown"), orders: orders)?.id, "same-node")
    }

    func testAChannelWithoutAnOrderHasNone() {
        let orders = [order(id: "no-channel", fundingTxid: nil), order(id: "other", fundingTxid: "other")]

        XCTAssertNil(ActivityItemViewModel.linkedOrder(for: closedChannel(fundingTxid: "funding", nodeId: "another-node"), orders: orders))
    }

    func testOnlyATransferToSpendingShowsTheOrderFees() {
        let order = order(id: "order", fundingTxid: "funding")

        XCTAssertEqual(ActivityItemViewModel.feeAmount(activity: activity(.sent, isTransfer: true), linkedOrder: order), 1520 + 2483)
        XCTAssertEqual(ActivityItemViewModel.feeAmount(activity: activity(.received, isTransfer: true), linkedOrder: order), 143)
        XCTAssertEqual(ActivityItemViewModel.feeAmount(activity: activity(.sent, isTransfer: false), linkedOrder: order), 143)
        XCTAssertEqual(ActivityItemViewModel.feeAmount(activity: activity(.sent, isTransfer: true), linkedOrder: nil), 143)
    }

    private func order(id: String, fundingTxid: String?, shortChannelId: String? = nil) -> IBtOrder {
        guard let fundingTxid else { return IBtOrder.mock(id: id) }
        var channel = IBtChannel.mock()
        channel.fundingTx = FundingTx(id: fundingTxid, vout: 0)
        channel.shortChannelId = shortChannelId
        return IBtOrder.mock(id: id, channel: channel)
    }

    private func closedChannel(fundingTxid: String, nodeId: String? = nil) -> ClosedChannelDetails {
        ClosedChannelDetails(
            channelId: "channel",
            counterpartyNodeId: nodeId ?? lspNodeId,
            fundingTxoTxid: fundingTxid,
            fundingTxoIndex: 0,
            channelValueSats: 100_000,
            closedAt: 0,
            outboundCapacityMsat: 0,
            inboundCapacityMsat: 0,
            counterpartyUnspendablePunishmentReserve: 0,
            unspendablePunishmentReserve: 0,
            forwardingFeeProportionalMillionths: 0,
            forwardingFeeBaseMsat: 0,
            channelName: "",
            channelClosureReason: ""
        )
    }

    private func activity(_ txType: PaymentType, isTransfer: Bool) -> Activity {
        .onchain(OnchainActivity(
            walletId: "wallet", id: "tx", txType: txType, txId: "tx", value: 1000, fee: 143, feeRate: 1,
            address: "bcrt1q", confirmed: true, timestamp: 1, isBoosted: false, boostTxIds: [],
            isTransfer: isTransfer, doesExist: true, confirmTimestamp: nil, channelId: "channel", transferTxId: nil,
            contact: nil, createdAt: 1, updatedAt: 1, seenAt: 1
        ))
    }
}
