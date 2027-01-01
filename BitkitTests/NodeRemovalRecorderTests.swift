@testable import Bitkit
import BitkitCore
import XCTest

/// The record for support of what ldk-node may have left.
final class NodeRemovalRecorderTests: XCTestCase {
    private var defaults: UserDefaults!
    private var now = Date(timeIntervalSince1970: 1000)

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "NodeRemovalRecorderTests")
        defaults.removePersistentDomain(forName: "NodeRemovalRecorderTests")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "NodeRemovalRecorderTests")
        super.tearDown()
    }

    private func recorder(_ change: (inout NodeRemovalRecorder.Sources) -> Void = { _ in }) -> NodeRemovalRecorder {
        var sources = NodeRemovalRecorder.Sources(
            channelEntryNames: { [] }, closedChannels: { [] }, orders: { [] }, cjitEntries: { [] }
        )
        change(&sources)
        return NodeRemovalRecorder(defaults: defaults, sources: sources, now: { self.now })
    }

    private func blocktank() throws -> BlocktankBackupV1 {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/android-backup/blocktank.json")
        return try JSONDecoder().decode(BlocktankBackupV1.self, from: AndroidBackupJson.normalized(Data(contentsOf: url)))
    }

    private func order(_ id: String, state: BtOrderState2, fundingTxid: String? = nil) throws -> IBtOrder {
        var order = try XCTUnwrap(blocktank().orders.first { $0.channel != nil })
        order.id = id
        order.state2 = state
        if let fundingTxid {
            order.channel?.fundingTx.id = fundingTxid
        } else {
            order.channel = nil
        }
        return order
    }

    private func closedChannel(_ txid: String, index: UInt32) -> ClosedChannelDetails {
        ClosedChannelDetails(
            channelId: "channel", counterpartyNodeId: "node", fundingTxoTxid: txid, fundingTxoIndex: index, channelValueSats: 1, closedAt: 1,
            outboundCapacityMsat: 0, inboundCapacityMsat: 0, counterpartyUnspendablePunishmentReserve: 0, unspendablePunishmentReserve: 0,
            forwardingFeeProportionalMillionths: 0, forwardingFeeBaseMsat: 0, channelName: "", channelClosureReason: ""
        )
    }

    func testTheSavedTotalAndSparksFirstBalanceAreWrittenOnce() {
        recorder().sparkAnswered(sats: 9)
        XCTAssertNil(recorder().record?.spending, "Nothing to compare it with")

        recorder().keepSavedTotal(3700)
        recorder().keepSavedTotal(1)
        XCTAssertEqual(recorder().record?.spending, .init(totalSats: 3700, foundAt: now))
        XCTAssertNil(recorder().record?.spending?.estimatedNodeSats)

        // Spark answers first at a later start
        let found = now
        now = Date(timeIntervalSince1970: 2000)
        recorder().sparkAnswered(sats: 3000)
        recorder().sparkAnswered(sats: 1)
        XCTAssertEqual(recorder().record?.spending, .init(totalSats: 3700, foundAt: found, sparkSats: 3000, sparkReadAt: now, sparkReading: .balance))
        XCTAssertEqual(recorder().record?.spending?.estimatedNodeSats, 700)
    }

    /// It starts at 0, and what it shows later is Spark's.
    func testAWalletOfThisVersionGetsNoSavedSpending() throws {
        recorder().keepSavedTotal(0)
        recorder().sparkAnswered(sats: 5000)
        recorder().keepSavedTotal(5000, savedSparkSats: 5000)
        XCTAssertNil(recorder().record?.spending)
        XCTAssertTrue(try XCTUnwrap(recorder().record?.supportText).contains("version with a node: none"))

        recorder().clear()
        recorder().keepSavedTotal(0, savedSparkSats: 0)
        XCTAssertEqual(recorder().record?.spending?.totalSats, 0, "A test build saved Spark's part")
    }

    func testAPaymentThatCameInMeanwhileMakesNoNegativeEstimate() {
        recorder().keepSavedTotal(3700)
        recorder().sparkAnswered(sats: 5000)
        XCTAssertEqual(recorder().record?.spending?.estimatedNodeSats, 0)
    }

    func testTheRecordSaysWhatSparksFirstNumberIs() throws {
        recorder().keepSavedTotal(3700)
        recorder().sparkIsUnsupported()
        XCTAssertNil(recorder().record?.spending?.estimatedNodeSats)
        XCTAssertTrue(try XCTUnwrap(recorder().record?.supportText).contains("Spark is not supported"))

        recorder().sparkAnswered(sats: 1000, isExiting: true)
        recorder().sparkIsUnsupported()
        XCTAssertEqual(recorder().record?.spending?.sparkReading, .duringExit)
        XCTAssertEqual(recorder().record?.spending?.sparkSats, 1000)
        XCTAssertNil(recorder().record?.spending?.estimatedNodeSats, "What the exit takes is missing in it")
        XCTAssertTrue(try XCTUnwrap(recorder().record?.supportText).contains("during a force transfer"))
    }

    func testSparksPartThatWasSavedMakesTheEstimate() throws {
        recorder().keepSavedTotal(3700, savedSparkSats: 3000)
        XCTAssertEqual(recorder().record?.spending?.estimatedNodeSats, 700, "Known before Spark answers")
        recorder().sparkAnswered(sats: 9000)
        XCTAssertEqual(recorder().record?.spending?.estimatedNodeSats, 700)
        XCTAssertTrue(try XCTUnwrap(recorder().record?.supportText).contains("as saved: 3000 sats"))
    }

    func testAPaidOrderWithoutAChannelIsCountedOnce() async throws {
        let orders = try [
            order("paid", state: .paid), order("opened", state: .executed, fundingTxid: "a"), order("created", state: .created),
            order("opened-paid", state: .paid, fundingTxid: "b"),
        ]
        func row(_ order: String?, channel: String? = nil) -> Bitkit.Transfer {
            Bitkit.Transfer(id: UUID().uuidString, type: .toSpending, amountSats: 1, channelId: channel, lspOrderId: order, createdAt: 1)
        }
        let rows = [row("paid"), row("open"), row("open"), row("opened"), row("known", channel: "channel"), row(nil)]
        try await recorder { $0.orders = { orders } }.recordOrders(openTransfers: rows)
        XCTAssertEqual(recorder().record?.paidOrdersWithoutChannel, ["paid", "open"])

        // Another phone with an earlier version brings a row and an order without a row later
        let later = try orders + [order("paid-later", state: .paid)]
        try await recorder { $0.orders = { later } }.recordOrders(openTransfers: [row("later"), row("opened"), row("paid")])
        XCTAssertEqual(recorder().record?.paidOrdersWithoutChannel, ["paid", "open", "paid-later", "later"])
    }

    func testTheChannelsAreTheEntriesWithoutAClose() async throws {
        let txids = (1 ... 5).map { String(repeating: "\($0)", count: 63) + "a" }
        let names = ["\(txids[0])_0", "\(txids[1])_1", "\(txids[2].uppercased())_0", "\(txids[3])_0", "\(txids[4])_7", "unreadable", "ab_0"]
        let orders = try [order("o", state: .executed, fundingTxid: txids[2])]
        var entry = try XCTUnwrap(blocktank().cjitEntries.first)
        entry.channel = try order("c", state: .executed, fundingTxid: txids[3].uppercased()).channel
        let entries = [entry]
        // The second has the funding transaction of the closed one and another output
        let closed = [closedChannel(txids[0].uppercased(), index: 0), closedChannel(txids[1], index: 0)]
        await recorder {
            $0.channelEntryNames = { names }
            $0.closedChannels = { closed }
            $0.orders = { orders }
            $0.cjitEntries = { entries }
        }.readWhatIsMissing()

        XCTAssertEqual(recorder().record?.channels, .init(entries: 7, open: 6, notBlocktank: 2, unknownOrigin: 2))
    }

    func testChannelsThatCannotBeReadAreReadAtALaterStart() async {
        recorder().keepSavedTotal(1)
        await recorder { $0.channelEntryNames = { throw URLError(.timedOut) } }.readWhatIsMissing()
        XCTAssertNil(recorder().record?.channels)
        XCTAssertTrue(recorder().record?.supportText.contains("last run: not read") == true)
        await recorder { $0.closedChannels = { throw URLError(.cannotOpenFile) } }.readWhatIsMissing()
        XCTAssertNil(recorder().record?.channels, "Every closed channel would count as open")

        await recorder { $0.channelEntryNames = { ["x"] } }.readWhatIsMissing()
        await recorder().readWhatIsMissing()
        XCTAssertEqual(recorder().record?.channels, .init(entries: 1, open: 1, notBlocktank: 0, unknownOrigin: 1), "Written once")
    }

    func testAnAnswerForAWipedWalletIsNotWritten() async {
        let wiped = recorder()
        await recorder { $0.channelEntryNames = {
            wiped.clear()
            return ["x"]
        } }.readWhatIsMissing()
        XCTAssertNil(recorder().record)
    }

    func testTheSupportTextHoldsNoTransactionAndNoNode() async throws {
        let txid = String(repeating: "a", count: 64)
        recorder().keepSavedTotal(3700)
        recorder().sparkAnswered(sats: 2000)
        await recorder { $0.channelEntryNames = { ["\(txid)_0"] } }.readWhatIsMissing()
        try await recorder().recordOrders(openTransfers: [
            Bitkit.Transfer(id: "t", type: .toSpending, amountSats: 1, fundingTxId: txid, lspOrderId: "order-1", createdAt: 1),
        ])

        let text = try XCTUnwrap(recorder().record?.supportText)
        XCTAssertFalse(text.contains(txid))
        for part in ["3700 sats", "2000 sats", "Estimate of the node's part: 1700 sats (above 1000: yes)", "1 open of 1 stored", "1 order-1"] {
            XCTAssertTrue(text.contains(part), "\(part) in \(text)")
        }
        XCTAssertEqual(LogService.shared.nodeRemovalRecord(recorder()).count, 1)
    }
}
