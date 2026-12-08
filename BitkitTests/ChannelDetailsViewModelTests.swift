@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

final class ChannelDetailsViewModelTests: XCTestCase {
    @MainActor
    func testDisplayShortChannelIdUsesOpenChannelScid() {
        let vm = ChannelDetailsViewModel.shared
        vm.foundChannel = ChannelDetails.mock(shortChannelId: 854_845_001_888_432_128)
        vm.linkedOrder = nil
        defer { resetDisplayState(vm) }

        XCTAssertEqual(vm.displayShortChannelId, "777477x916x0")
    }

    @MainActor
    func testDisplayShortChannelIdUsesConfidentlyLinkedOrderForClosedChannel() {
        let vm = ChannelDetailsViewModel.shared
        // Closed channels are not stored with a scid; an order matched by funding tx supplies it.
        vm.foundChannel = makeClosedChannel(fundingTxoTxid: "fundingtxid")
        var channel = IBtChannel.mock()
        channel.fundingTx = FundingTx(id: "fundingtxid", vout: 0)
        channel.shortChannelId = "854845001888432128"
        vm.linkedOrder = IBtOrder.mock(channel: channel)
        defer { resetDisplayState(vm) }

        XCTAssertEqual(vm.displayShortChannelId, "777477x916x0")
    }

    @MainActor
    func testDisplayShortChannelIdKeepsClnFormLinkedOrderScidForClosedChannel() {
        let vm = ChannelDetailsViewModel.shared
        // Blocktank delivers the order scid already in `block x tx x output` form; it is kept as-is.
        vm.foundChannel = makeClosedChannel(fundingTxoTxid: "fundingtxid")
        var channel = IBtChannel.mock()
        channel.fundingTx = FundingTx(id: "fundingtxid", vout: 0)
        channel.shortChannelId = "792906x599x1"
        vm.linkedOrder = IBtOrder.mock(channel: channel)
        defer { resetDisplayState(vm) }

        XCTAssertEqual(vm.displayShortChannelId, "792906x599x1")
    }

    @MainActor
    func testDisplayIgnoresWeaklyLinkedOrder() {
        let vm = ChannelDetailsViewModel.shared
        // Funding txids differ, so the order is only a loose counterparty match and could belong to
        // another channel with the same LSP: its scid and funding tx must not be shown.
        vm.foundChannel = makeClosedChannel(fundingTxoTxid: "commitmenttxid", fundingTxoIndex: 0)
        var channel = IBtChannel.mock()
        channel.fundingTx = FundingTx(id: "otherchannelfundingtxid", vout: 9)
        channel.shortChannelId = "854845001888432128"
        vm.linkedOrder = IBtOrder.mock(channel: channel)
        defer { resetDisplayState(vm) }

        XCTAssertNil(vm.displayShortChannelId)
        XCTAssertEqual(vm.displayChannelPoint, "commitmenttxid:0")
        XCTAssertEqual(vm.displayFundingTxid, "commitmenttxid")
    }

    @MainActor
    func testDisplayChannelPointUsesChannelOwnFundingOutpoint() {
        let vm = ChannelDetailsViewModel.shared
        vm.foundChannel = makeClosedChannel(fundingTxoTxid: "fundingtxid", fundingTxoIndex: 2)
        var channel = IBtChannel.mock()
        channel.fundingTx = FundingTx(id: "differenttxid", vout: 9)
        vm.linkedOrder = IBtOrder.mock(channel: channel)
        defer { resetDisplayState(vm) }

        XCTAssertEqual(vm.displayChannelPoint, "fundingtxid:2")
        XCTAssertEqual(vm.displayFundingTxid, "fundingtxid")
    }

    @MainActor
    func testDisplayValuesAreNilWhenUnavailable() {
        let vm = ChannelDetailsViewModel.shared
        vm.foundChannel = makeClosedChannel(fundingTxoTxid: "")
        vm.linkedOrder = nil
        defer { resetDisplayState(vm) }

        XCTAssertNil(vm.displayShortChannelId)
        XCTAssertNil(vm.displayChannelPoint)
        XCTAssertNil(vm.displayFundingTxid)
    }

    @MainActor
    private func resetDisplayState(_ vm: ChannelDetailsViewModel) {
        vm.foundChannel = nil
        vm.linkedOrder = nil
    }

    func testOrderChannelMatchesTheOrderFundingOutput() {
        var channel = IBtChannel.mock()
        channel.fundingTx = FundingTx(id: "fundingtxid", vout: 1)
        let order = IBtOrder.mock(channel: channel)
        let otherOutput = makeClosedChannel(fundingTxoTxid: "fundingtxid", fundingTxoIndex: 0)
        let orderOutput = makeClosedChannel(fundingTxoTxid: "fundingtxid", fundingTxoIndex: 1)

        let found = ChannelDetailsViewModel.orderChannel(for: order, open: [], closed: [otherOutput, orderOutput])

        XCTAssertEqual(found?.fundingTxoVout, 1)
        XCTAssertNil(ChannelDetailsViewModel.orderChannel(for: order, open: [], closed: [otherOutput]))
    }

    func testOrderChannelPrefersTheOpenChannel() {
        let open = ChannelDetails.mock()
        var channel = IBtChannel.mock()
        channel.fundingTx = FundingTx(id: open.displayedFundingTxoTxid ?? "", vout: 0)
        let order = IBtOrder.mock(channel: channel)
        let closed = makeClosedChannel(fundingTxoTxid: open.displayedFundingTxoTxid ?? "", fundingTxoIndex: 0)

        let found = ChannelDetailsViewModel.orderChannel(for: order, open: [open], closed: [closed])

        XCTAssertFalse(found?.isClosed ?? true)
    }

    private func makeClosedChannel(fundingTxoTxid: String, fundingTxoIndex: UInt32 = 0) -> ClosedChannelDetails {
        ClosedChannelDetails(
            channelId: "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
            counterpartyNodeId: "03e7156ae33b0a208d0744199163177e909e80176e55d97a2f221ede0f934dd9ad",
            fundingTxoTxid: fundingTxoTxid,
            fundingTxoIndex: fundingTxoIndex,
            channelValueSats: 100_000,
            closedAt: 0,
            outboundCapacityMsat: 0,
            inboundCapacityMsat: 0,
            counterpartyUnspendablePunishmentReserve: 0,
            unspendablePunishmentReserve: 0,
            forwardingFeeProportionalMillionths: 0,
            forwardingFeeBaseMsat: 0,
            channelName: "",
            channelClosureReason: "commitmentTxConfirmed"
        )
    }
}
