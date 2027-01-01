@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

/// `OnchainEventPump` on bitkit-core's own activity database, with the app's live calls. The activities "of a
/// released version" are written by the code that writes them today, from ldk-node's payments, so the tests compare
/// what both paths store for the same transaction. The node types are only in this file's fixtures.
final class OnchainEventActivityTests: XCTestCase {
    private let database = FileManager.default.temporaryDirectory
        .appendingPathComponent("OnchainEventActivityTests-\(UUID().uuidString)", isDirectory: true)
    private var wallet: FakeOnchainWallet!
    private var pump: OnchainEventPump!
    private var notices: NoticeLog!

    private static let now = Date()
    private static var nowSeconds: UInt64 {
        UInt64(now.timeIntervalSince1970)
    }

    private static let ours = "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"
    private static let theirs = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
    private var activity: Bitkit.ActivityService {
        Bitkit.CoreService.shared.activity
    }

    override func setUp() async throws {
        try await super.setUp()
        snapshotAppDefaults("activityDetachedContacts", "onchainAddress")
        _ = Bitkit.CoreService.shared
        await drainCoreServiceQueue()
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        _ = try initDb(basePath: database.path)
        UserDefaults.standard.set(Self.ours, forKey: "onchainAddress")

        wallet = FakeOnchainWallet(name: "wallet", log: CallLog())
        let failures = FailureBox()
        var environment = OnchainEventPumpEnvironment.live
        environment.sparkWithdrawalTxids = { [] }
        environment.sparkDepositTxids = { [] }
        environment.loadFailures = { _ in failures.value }
        environment.saveFailures = {
            failures.value = $1
            return true
        }
        environment.now = { Self.now }
        // All fixtures pay to one address, and history that pays a shown one is announced, see `OnchainEventPumpTests`
        environment.shownAddresses = { [] }
        pump = OnchainEventPump(environment: environment)
        let log = NoticeLog()
        notices = log
        await pump.setEffects(OnchainEventEffects(notice: { log.add($0) }))
    }

    override func tearDown() async throws {
        Bitkit.CoreService.shared.activity.setPrivatePaykitContactResolvers(invoice: nil, onchainAddresses: nil)
        await drainCoreServiceQueue()
        await repointCoreToAppStorage()
        try? FileManager.default.removeItem(at: database)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private static func txid(_ number: Int) -> String {
        String(format: "%064x", number)
    }

    /// The id ldk-node gives the payment of a transaction: the txid's bytes in the order they are stored, which is
    /// the reverse of the order a txid is written in.
    private static func ldkPaymentId(_ txid: String) -> String {
        stride(from: 0, to: txid.count, by: 2).reversed().map { offset in
            let start = txid.index(txid.startIndex, offsetBy: offset)
            return String(txid[start ..< txid.index(start, offsetBy: 2)])
        }.joined()
    }

    /// What bitkit-core's wallet tells of a transaction that took `sent` from the wallet and paid it `received`.
    private static func transaction(sent: UInt64, received: UInt64, fee: UInt64?, inputs: [BitkitCore.TxInput] = []) -> OnchainEventTransaction {
        OnchainEventTransaction(
            amountSats: Int64(received) - Int64(sent), feeSats: fee, feeRate: fee.map { OnchainFeeRate(satPerKwu: $0 * 1000 / 560) },
            address: sent > received ? theirs : ours, firstSeen: nowSeconds - 30, inputs: inputs,
            outputs: [BitkitCore.TxOutput(
                scriptpubkey: "0014ab",
                scriptpubkeyType: "p2wpkh",
                scriptpubkeyAddress: ours,
                value: Int64(received),
                n: 0
            )]
        )
    }

    private static func received(
        _ txid: String, sent: UInt64 = 0, received: UInt64 = 50000, fee: UInt64? = nil, own: Bool = false, history: Bool = false,
        inputs: [BitkitCore.TxInput] = []
    ) -> OnchainWalletEvent {
        let transaction = transaction(sent: sent, received: received, fee: fee, inputs: inputs)
        return OnchainWalletEvent(id: 0, txid: txid, own: own, history: history, kind: .received(transaction: transaction))
    }

    private static func confirmed(
        _ txid: String, sent: UInt64 = 0, received: UInt64 = 50000, fee: UInt64? = nil, at blockTime: UInt64 = nowSeconds - 600,
        own: Bool = false, history: Bool = false
    ) -> OnchainWalletEvent {
        OnchainWalletEvent(
            id: 0, txid: txid, own: own, history: history,
            kind: .confirmed(
                transaction: transaction(sent: sent, received: received, fee: fee), blockHash: String(repeating: "00", count: 32),
                blockHeight: 7, blockTime: blockTime
            )
        )
    }

    private static func event(_ txid: String, _ kind: OnchainWalletEventKind, own: Bool = false) -> OnchainWalletEvent {
        OnchainWalletEvent(id: 0, txid: txid, own: own, history: false, kind: kind)
    }

    /// The payment ldk-node reports for the same transaction: `Wallet::update_payment_store` of ldk-node v0.7.0-rc.94.
    private static func ldkPayment(
        _ txid: String, sent: UInt64 = 0, received: UInt64 = 50000, fee: UInt64? = nil, confirmedAt: UInt64? = nil, updatedAt: UInt64
    ) -> LDKNode.PaymentDetails {
        let knownFee = fee ?? 0
        let outbound = sent > received
        let amount = outbound ? sent.saturatingSub(knownFee).saturatingSub(received) : received.saturatingSub(sent.saturatingSub(knownFee))
        let status: ConfirmationStatus = confirmedAt.map {
            .confirmed(blockHash: String(repeating: "00", count: 32), height: 7, timestamp: $0)
        } ?? .unconfirmed
        return LDKNode.PaymentDetails(
            id: ldkPaymentId(txid), kind: .onchain(txid: txid, status: status), amountMsat: amount * 1000, feePaidMsat: knownFee * 1000,
            direction: outbound ? .outbound : .inbound, status: .pending, latestUpdateTimestamp: updatedAt
        )
    }

    /// Stores the activity as the released versions do when the node reports the payment.
    private func storeAsReleased(_ payment: LDKNode.PaymentDetails, received: UInt64 = 50000) async throws {
        guard case let .onchain(txid, _) = payment.kind else { return }
        let details = BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: txid, amountSats: Int64(received), inputs: [],
            outputs: [BitkitCore.TxOutput(
                scriptpubkey: "0014ab",
                scriptpubkeyType: "p2wpkh",
                scriptpubkeyAddress: Self.ours,
                value: Int64(received),
                n: 0
            )]
        )
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }
        try await ReleasedActivityWriter().store(payment)
    }

    private func stored(_ txid: String, file: StaticString = #filePath, line: UInt = #line) async throws -> OnchainActivity {
        let found = try await activity.getOnchainActivityByTxId(txid: txid)
        return try XCTUnwrap(found, "no activity of \(txid)", file: file, line: line)
    }

    private func onchainCount() async throws -> Int {
        try await activity.get(filter: .onchain).count
    }

    @discardableResult
    private func apply(_ events: [OnchainWalletEvent]) async throws -> OnchainEventDrainResult {
        wallet.addEvents(events)
        return try await pump.drain(wallet, walletIndex: 0)
    }

    private static func hardwareActivity(_ txid: String) -> OnchainActivity {
        OnchainActivity(
            walletId: "trezor:wallet", id: txid, txType: .received, txId: txid, value: 777, fee: 0, feeRate: 1, address: "bcrt1qhardware",
            confirmed: false, timestamp: 1000, isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: nil,
            channelId: nil, transferTxId: nil, contact: nil, createdAt: 1000, updatedAt: 1000, seenAt: nil
        )
    }

    /// The activity without the times of the database's own writes.
    private static func comparable(_ activity: OnchainActivity) -> OnchainActivity {
        var copy = activity
        copy.createdAt = nil
        copy.updatedAt = nil
        return copy
    }

    // MARK: - New payments

    func testANewPaymentIsOneActivityWithItsDetailsAndIsAnnouncedOnce() async throws {
        let txid = Self.txid(1)

        try await apply([Self.received(txid)])

        var payment = try await stored(txid)
        XCTAssertEqual(payment.id, txid)
        XCTAssertEqual(payment.walletId, WalletScope.default)
        XCTAssertEqual(payment.txType, .received)
        XCTAssertEqual(payment.value, 50000)
        XCTAssertEqual(payment.fee, 0)
        XCTAssertEqual(payment.address, Self.ours)
        XCTAssertEqual(payment.timestamp, Self.nowSeconds - 30)
        XCTAssertFalse(payment.confirmed)
        XCTAssertTrue(payment.doesExist)
        XCTAssertNotNil(payment.seenAt)
        let details = try await activity.getTransactionDetails(txid: txid)
        XCTAssertEqual(details?.amountSats, 50000)
        XCTAssertEqual(notices.all, [.received(txid: txid, sats: 50000)])

        try await apply([Self.confirmed(txid)])

        payment = try await stored(txid)
        XCTAssertTrue(payment.confirmed)
        XCTAssertEqual(payment.confirmTimestamp, Self.nowSeconds - 600)
        XCTAssertEqual(payment.timestamp, Self.nowSeconds - 600)
        XCTAssertEqual(notices.all.count, 1)
        let count = try await onchainCount()
        XCTAssertEqual(count, 1)
    }

    func testAnOwnPaymentHasTheValueWithoutTheFeeAndIsNotAnnounced() async throws {
        let txid = Self.txid(2)

        try await apply([Self.received(txid, sent: 100_000, received: 59700, fee: 300, own: true)])

        let payment = try await stored(txid)
        XCTAssertEqual(payment.txType, .sent)
        XCTAssertEqual(payment.value, 40000)
        XCTAssertEqual(payment.fee, 300)
        XCTAssertEqual(payment.address, Self.theirs)
        XCTAssertNil(payment.seenAt)
        XCTAssertTrue(notices.all.isEmpty)
    }

    func testEventsReadAgainAfterTheAppDiedMakeNoSecondActivityTagOrNotice() async throws {
        let txid = Self.txid(3)
        try await activity.addPreActivityMetadata(BitkitCore.PreActivityMetadata(
            walletId: WalletScope.default, paymentId: Self.ours, tags: ["rent"], paymentHash: nil, txId: nil, address: Self.ours,
            isReceive: true, feeRate: 0, isTransfer: false, channelId: nil, createdAt: Self.nowSeconds - 100
        ))
        wallet.acknowledgeError = OnchainWalletError.Persistence(reason: "died")
        do {
            try await apply([Self.received(txid)])
            XCTFail("the drain did not fail")
        } catch {}
        let first = try await stored(txid)
        var tags = try await activity.tags(forActivity: first.id)
        XCTAssertEqual(tags, ["rent"])
        // The user removes the tag before the events are read again
        try await activity.dropTags(fromActivity: first.id, ["rent"])

        wallet.acknowledgeError = nil
        try await pump.drain(wallet, walletIndex: 0)

        let second = try await stored(txid)
        XCTAssertEqual(Self.comparable(second), Self.comparable(first))
        tags = try await activity.tags(forActivity: second.id)
        XCTAssertEqual(tags, [])
        let count = try await onchainCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(notices.all, [.received(txid: txid, sats: 50000)])
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
    }

    func testEveryEventGoesToTheWalletsOwnActivitiesAndLeavesAHardwareWalletsAlone() async throws {
        let txid = Self.txid(4)
        let hardware = Self.hardwareActivity(txid)
        try await activity.insert(.onchain(hardware))

        try await apply([Self.confirmed(txid)])

        let own = try await stored(txid)
        XCTAssertEqual(own.walletId, WalletScope.default)
        let found = try await activity.getOnchainActivityByTxId(txid: txid, walletId: "trezor:wallet")
        let other = try XCTUnwrap(found)
        XCTAssertEqual(Self.comparable(other), Self.comparable(hardware))
    }

    func testAReplacementLeavesAHardwareWalletsActivitiesOfTheSameTransactionsAlone() async throws {
        let original = Self.txid(5)
        let replacement = Self.txid(6)
        for txid in [original, replacement] {
            try await activity.insert(.onchain(Self.hardwareActivity(txid)))
        }

        try await apply([
            Self.received(original, sent: 100_000, received: 59440, fee: 560, own: true),
            Self.received(replacement, sent: 100_000, received: 58600, fee: 1400, own: true),
            Self.event(original, .replaced(conflicts: [replacement]), own: true),
        ])

        let own = try await stored(replacement)
        XCTAssertEqual(own.boostTxIds, [original])
        let replaced = try await stored(original)
        XCTAssertFalse(replaced.doesExist)
        for txid in [original, replacement] {
            let found = try await activity.getOnchainActivityByTxId(txid: txid, walletId: "trezor:wallet")
            let other = try XCTUnwrap(found)
            XCTAssertEqual(Self.comparable(other), Self.comparable(Self.hardwareActivity(txid)))
        }
    }

    func testEachReplacementOfAPaymentKeepsItsOwnFeeAndRate() async throws {
        let original = Self.txid(7)
        let first = Self.txid(8)
        let second = Self.txid(9)
        try await apply([
            Self.received(original, sent: 100_000, received: 59440, fee: 560, own: true),
            Self.received(first, sent: 100_000, received: 58600, fee: 1400, own: true),
            Self.event(original, .replaced(conflicts: [first]), own: true),
        ])
        try await apply([
            Self.received(second, sent: 100_000, received: 56500, fee: 3500, own: true),
            Self.event(first, .replaced(conflicts: [second]), own: true),
            Self.confirmed(second, sent: 100_000, received: 56500, fee: 3500, own: true),
            Self.event(second, .reorged, own: true),
        ])

        for (txid, fee, rate) in [(original, 560, 4), (first, 1400, 10), (second, 3500, 25)] as [(String, UInt64, UInt64)] {
            let payment = try await stored(txid)
            XCTAssertEqual(payment.fee, fee)
            XCTAssertEqual(payment.feeRate, rate)
            XCTAssertEqual(payment.doesExist, txid == second)
        }
    }

    /// The first version of a boosted payment is mined. Each of these replacements names it.
    func testAPaymentMinedInsteadOfItsReplacementIsNoBoost() async throws {
        let first = Self.txid(88)
        let second = Self.txid(89)
        try await applyBoost(of: first, by: second)
        try await apply([Self.firstVersion(first, isMined: true), Self.event(second, .replaced(conflicts: [first]), own: true)])
        try await assertSentWithItsOwnFee(first, insteadOf: second, isMarked: true)
    }

    func testAPaymentMinedInsteadOfAReplacementThatWasDroppedIsNoBoost() async throws {
        let first = Self.txid(84)
        let second = Self.txid(85)
        try await applyBoost(of: first, by: second)
        try await apply([Self.firstVersion(first, isMined: true)])
        // A row that is built here is not built again when only the replacement changes
        let isChild = await activity.isCpfpChildTransaction(txId: first)
        XCTAssertFalse(isChild)
        try await apply([Self.event(second, .evicted, own: true)])
        try await assertSentWithItsOwnFee(first, insteadOf: second, isMarked: false)
    }

    func testAPaymentMinedAfterItsVersionsChangedPlacesTwiceIsNoBoost() async throws {
        let first = Self.txid(86)
        let second = Self.txid(87)
        try await applyBoost(of: first, by: second)
        try await apply([Self.firstVersion(first), Self.event(second, .replaced(conflicts: [first]), own: true)])
        try await apply([Self.secondVersion(second), Self.event(first, .replaced(conflicts: [second]), own: true)])
        try await apply([Self.firstVersion(first, isMined: true), Self.event(second, .replaced(conflicts: [first]), own: true)])
        try await assertSentWithItsOwnFee(first, insteadOf: second, isMarked: false)
    }

    func testAnIncomingPaymentMinedInsteadOfItsReplacementIsNoBoost() async throws {
        let first = Self.txid(90)
        let second = Self.txid(91)
        try await apply([Self.received(first)])
        try await apply([Self.received(second), Self.event(first, .replaced(conflicts: [second]))])
        try await apply([Self.confirmed(first), Self.event(second, .evicted)])
        let mined = try await stored(first)
        XCTAssertTrue(mined.doesExist && !mined.isBoosted && mined.txType == .received)
        let isChild = await activity.isCpfpChildTransaction(txId: first)
        XCTAssertFalse(isChild)
    }

    /// Both rows as the import of a React Native wallet leaves them.
    func testAnImportedChildIsABoostWhateverItsTypeAndThatOfItsParent() async throws {
        func insert(_ txid: String, _ type: PaymentType, child: String? = nil) async throws {
            try await activity.insert(.onchain(OnchainActivity(
                walletId: WalletScope.default, id: txid, txType: type, txId: txid, value: 40000, fee: 300, feeRate: 9, address: "bcrt1qstored",
                confirmed: true, timestamp: 500, isBoosted: child != nil, boostTxIds: child.map { [$0] } ?? [], isTransfer: false,
                doesExist: true, confirmTimestamp: 600, channelId: nil, transferTxId: nil, contact: nil, createdAt: 500, updatedAt: 500, seenAt: 500
            )))
        }
        let types: [(parent: PaymentType, child: PaymentType)] = [(.received, .sent), (.received, .received), (.sent, .sent)]
        for (index, type) in types.enumerated() {
            let parent = Self.txid(100 + 2 * index)
            let child = Self.txid(101 + 2 * index)
            try await insert(parent, type.parent, child: child)
            try await insert(child, type.child)
            let isChild = await activity.isCpfpChildTransaction(txId: child)
            XCTAssertTrue(isChild, "\(type)")
            let isParentAChild = await activity.isCpfpChildTransaction(txId: parent)
            XCTAssertFalse(isParentAChild, "\(type)")
        }
    }

    private static func firstVersion(_ txid: String, isMined: Bool = false) -> OnchainWalletEvent {
        isMined ? confirmed(txid, sent: 100_000, received: 59440, fee: 560, own: true)
            : received(txid, sent: 100_000, received: 59440, fee: 560, own: true)
    }

    private static func secondVersion(_ txid: String) -> OnchainWalletEvent {
        received(txid, sent: 100_000, received: 58600, fee: 1400, own: true)
    }

    private func applyBoost(of first: String, by second: String) async throws {
        try await apply([Self.firstVersion(first)])
        try await apply([Self.secondVersion(second), Self.event(first, .replaced(conflicts: [second]), own: true)])
    }

    /// `isMarked`: whether bitkit-core marked the mined version as boosted, by the version that is gone.
    private func assertSentWithItsOwnFee(
        _ txid: String, insteadOf gone: String, isMarked: Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let mined = try await stored(txid)
        let other = try await stored(gone)
        XCTAssertTrue(mined.doesExist && mined.confirmed && mined.txType == .sent, file: file, line: line)
        XCTAssertEqual(mined.isBoosted, isMarked, file: file, line: line)
        XCTAssertFalse(other.doesExist, file: file, line: line)
        XCTAssertEqual(other.boostTxIds, [txid], file: file, line: line)
        XCTAssertEqual([mined.value, mined.fee], [40000, 560], file: file, line: line)
        for version in [txid, gone] {
            let isChild = await activity.isCpfpChildTransaction(txId: version)
            XCTAssertFalse(isChild, file: file, line: line)
        }
    }

    // MARK: - Activities of a released version

    func testBothPathsStoreTheSameNumbersForTheSameTransaction() async throws {
        let cases: [(name: String, sent: UInt64, received: UInt64, fee: UInt64?)] = [
            ("an incoming payment", 0, 50000, nil),
            ("a payment with change", 100_000, 59700, 300),
            ("a payment of everything", 100_000, 0, 300),
            ("a payment to the wallet itself", 100_000, 99700, 300),
            ("a payment whose fee is not known", 100_000, 59700, nil),
        ]
        for (index, entry) in cases.enumerated() {
            let txid = Self.txid(100 + index)
            let blockTime = Self.nowSeconds - 600
            let payment = Self.ldkPayment(
                txid, sent: entry.sent, received: entry.received, fee: entry.fee, confirmedAt: blockTime, updatedAt: Self.nowSeconds - 30
            )
            try await storeAsReleased(payment, received: entry.received)
            let released = try await stored(txid)
            let deleted = try await activity.delete(id: released.id)
            XCTAssertTrue(deleted)

            try await apply([Self.confirmed(txid, sent: entry.sent, received: entry.received, fee: entry.fee, at: blockTime, history: true)])
            let core = try await stored(txid)

            XCTAssertEqual(core.txType, released.txType, entry.name)
            XCTAssertEqual(core.value, released.value, entry.name)
            XCTAssertEqual(core.fee, released.fee, entry.name)
            XCTAssertEqual(core.confirmed, released.confirmed, entry.name)
            XCTAssertEqual(core.confirmTimestamp, released.confirmTimestamp, entry.name)
            XCTAssertEqual(core.timestamp, released.timestamp, entry.name)
            XCTAssertEqual(core.doesExist, released.doesExist, entry.name)
            XCTAssertEqual(core.isTransfer, released.isTransfer, entry.name)
            if entry.sent <= entry.received {
                XCTAssertEqual(core.address, released.address, entry.name)
            }
            // The one difference: ldk-node's payment id is the txid with its bytes reversed
            XCTAssertEqual(released.id, Self.ldkPaymentId(txid), entry.name)
            XCTAssertEqual(core.id, txid, entry.name)
        }
        XCTAssertTrue(notices.all.isEmpty)
    }

    func testAnIncomingPaymentOfAReleasedVersionKeepsItsIdTagsContactTimeAndNumbers() async throws {
        let txid = Self.txid(10)
        let contact = "pubky" + String(repeating: "y", count: 52)
        try await storeAsReleased(Self.ldkPayment(txid, updatedAt: Self.nowSeconds - 5000))
        var before = try await stored(txid)
        XCTAssertEqual(before.id, Self.ldkPaymentId(txid))
        try await activity.appendTags(toActivity: before.id, ["rent", "june"])
        try await activity.setContact(contact, forActivity: before.id)
        await activity.markActivityAsSeen(id: before.id, seenAt: 4242)
        before = try await stored(txid)

        // The first scan of the new wallet finds it in a block
        let blockTime = Self.nowSeconds - 3000
        try await apply([Self.confirmed(txid, at: blockTime, history: true)])

        let after = try await stored(txid)
        var expected = before
        expected.confirmed = true
        expected.confirmTimestamp = blockTime
        XCTAssertEqual(Self.comparable(after), Self.comparable(expected))
        XCTAssertEqual(after.timestamp, Self.nowSeconds - 5000)
        XCTAssertEqual(after.seenAt, 4242)
        let tags = try await activity.tags(forActivity: after.id)
        XCTAssertEqual(Set(tags), ["rent", "june"])
        let count = try await onchainCount()
        XCTAssertEqual(count, 1)
        XCTAssertTrue(notices.all.isEmpty)
    }

    func testAPaymentSentByAReleasedVersionKeepsItsAmountFeeRateAndAddress() async throws {
        let txid = Self.txid(11)
        let created = await activity.createSentOnchainActivityFromSendResult(
            txid: txid, address: "bcrt1qrecipient", amount: 40000, fee: 300, feeRate: 7, feeIsExact: true
        )
        XCTAssertTrue(created)
        try await storeAsReleased(Self.ldkPayment(txid, sent: 100_000, received: 59700, fee: 300, updatedAt: Self.nowSeconds + 100), received: 59700)
        let before = try await stored(txid)
        XCTAssertEqual(before.id, txid)
        XCTAssertEqual([before.value, before.fee, before.feeRate], [40000, 300, 7])

        let blockTime = Self.nowSeconds - 60
        try await apply([
            Self.received(txid, sent: 100_000, received: 59700, fee: 300, history: true),
            Self.confirmed(txid, sent: 100_000, received: 59700, fee: 300, at: blockTime),
        ])

        let after = try await stored(txid)
        var expected = before
        expected.confirmed = true
        expected.confirmTimestamp = blockTime
        expected.timestamp = min(before.timestamp, blockTime)
        XCTAssertEqual(Self.comparable(after), Self.comparable(expected))
        XCTAssertEqual(after.address, "bcrt1qrecipient")
        XCTAssertTrue(notices.all.isEmpty)
    }

    func testAFeeBumpOfAReleasedVersionStaysOnePayment() async throws {
        let original = Self.txid(20)
        let replacement = Self.txid(21)
        // What a released version leaves after its fee bump: the replaced payment hidden, the replacement linked to it
        for txid in [original, replacement] {
            _ = await activity.createSentOnchainActivityFromSendResult(
                txid: txid, address: "bcrt1qrecipient", amount: 40000, fee: txid == original ? 300 : 900, feeRate: txid == original ? 2 : 6,
                feeIsExact: true
            )
        }
        try await activity.appendTags(toActivity: original, ["rent"])
        try await ReleasedActivityWriter().replace(original, by: replacement)
        let before = try await stored(replacement)
        XCTAssertEqual(before.boostTxIds, [original])
        let hidden = try await stored(original)
        XCTAssertFalse(hidden.doesExist)

        // The new wallet's first scan lists the replacement only
        let blockTime = Self.nowSeconds - 60
        try await apply([Self.confirmed(replacement, sent: 100_000, received: 59100, fee: 900, at: blockTime, history: true)])

        let after = try await stored(replacement)
        var expected = before
        expected.confirmed = true
        expected.confirmTimestamp = blockTime
        expected.timestamp = min(before.timestamp, blockTime)
        XCTAssertEqual(Self.comparable(after), Self.comparable(expected))
        let stillHidden = try await stored(original)
        XCTAssertEqual(Self.comparable(stillHidden), Self.comparable(hidden))
        let tags = try await activity.tags(forActivity: after.id)
        XCTAssertEqual(tags, ["rent"])
        let count = try await onchainCount()
        XCTAssertEqual(count, 2)
        XCTAssertTrue(notices.all.isEmpty)
    }

    func testABoostedMarkGoesWithTheLastChildAndComesBackWithIt() async throws {
        let (parent, sent) = (Self.txid(40), Self.txid(41))
        let (first, second) = (Self.txid(42), Self.txid(43))
        try await storeAsReleased(Self.ldkPayment(parent, updatedAt: Self.nowSeconds - 500))
        try await storeAsReleased(
            Self.ldkPayment(sent, sent: 50000, received: 47300, fee: 2700, updatedAt: Self.nowSeconds - 400), received: 47300
        )
        // An own payment that was replaced names the one that replaced it
        var replaced = try await stored(sent)
        replaced.isBoosted = true
        replaced.boostTxIds = [first]
        try await activity.update(id: replaced.id, activity: .onchain(replaced))
        await activity.linkCpfpChild(first, parents: [parent])
        await activity.linkCpfpChild(second, parents: [parent])
        let both = await activity.getTxIdsInBoostTxIds()
        XCTAssertTrue(both.isSuperset(of: [first, second]))

        await activity.unlinkCpfpChild(second, parents: [parent, sent])
        var received = try await stored(parent)
        XCTAssertEqual(received.boostTxIds, [first])
        XCTAssertTrue(received.isBoosted, "another child is left")
        let one = await activity.getTxIdsInBoostTxIds()
        XCTAssertTrue(one.contains(first))
        XCTAssertFalse(one.contains(second))

        await activity.unlinkCpfpChild(first, parents: [parent, sent])
        received = try await stored(parent)
        XCTAssertEqual(received.boostTxIds, [])
        XCTAssertFalse(received.isBoosted)
        let own = try await stored(sent)
        XCTAssertEqual(own.boostTxIds, [first])
        XCTAssertTrue(own.isBoosted)

        await activity.linkCpfpChild(first, parents: [parent])
        received = try await stored(parent)
        XCTAssertEqual(received.boostTxIds, [first])
        XCTAssertTrue(received.isBoosted)
    }

    func testAnIncomingPaymentBoostedByAReleasedVersionKeepsItsBoost() async throws {
        let parent = Self.txid(30)
        let child = Self.txid(31)
        try await storeAsReleased(Self.ldkPayment(parent, updatedAt: Self.nowSeconds - 500))
        var boosted = try await stored(parent)
        // As `boostOnchainTransaction` leaves the parent of a CPFP
        boosted.isBoosted = true
        boosted.boostTxIds = [child]
        try await activity.update(id: boosted.id, activity: .onchain(boosted))
        await activity.markActivityAsSeen(id: boosted.id, seenAt: 99)
        // The child pays the wallet itself: ldk-node reports a payment of nothing with a fee
        try await storeAsReleased(
            Self.ldkPayment(child, sent: 50000, received: 47300, fee: 2700, updatedAt: Self.nowSeconds - 400), received: 47300
        )
        let parentBefore = try await stored(parent)
        let childBefore = try await stored(child)
        XCTAssertEqual([childBefore.value, childBefore.fee], [0, 2700])

        let blockTime = Self.nowSeconds - 60
        try await apply([
            Self.confirmed(parent, at: blockTime, history: true),
            Self.confirmed(child, sent: 50000, received: 47300, fee: 2700, at: blockTime, history: true),
        ])

        let parentAfter = try await stored(parent)
        let childAfter = try await stored(child)
        var expectedParent = parentBefore
        expectedParent.confirmed = true
        expectedParent.confirmTimestamp = blockTime
        XCTAssertEqual(Self.comparable(parentAfter), Self.comparable(expectedParent))
        var expectedChild = childBefore
        expectedChild.confirmed = true
        expectedChild.confirmTimestamp = blockTime
        // ldk-node's payment has no address for a payment that goes out; the event has one
        XCTAssertEqual(childBefore.address, "Loading...")
        expectedChild.address = Self.theirs
        XCTAssertEqual(Self.comparable(childAfter), Self.comparable(expectedChild))
        let isChild = await activity.isCpfpChildTransaction(txId: child)
        XCTAssertTrue(isChild)
        let count = try await onchainCount()
        XCTAssertEqual(count, 2)
        XCTAssertTrue(notices.all.isEmpty)
    }

    func testAPaymentReactNativeBoostedStaysOneEntry() async throws {
        // An earlier version migrated these from React Native: one activity per boosted payment, with the parent's
        // txid as its id and the child's as its txid
        let rows: [(name: String, parent: String, child: String, type: PaymentType, value: UInt64)] = [
            ("outgoing", Self.txid(40), Self.txid(41), .sent, 40000),
            ("incoming", Self.txid(42), Self.txid(43), .received, 50000),
        ]
        for row in rows {
            let entry = OnchainActivity(
                walletId: WalletScope.default, id: row.parent, txType: row.type, txId: row.child, value: row.value, fee: 300, feeRate: 9,
                address: "bcrt1qstored", confirmed: false, timestamp: 500, isBoosted: true, boostTxIds: [], isTransfer: false,
                doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: 500, updatedAt: 500,
                seenAt: 500
            )
            try await activity.insert(.onchain(entry))
            // An insert does not store it
            await activity.markActivityAsSeen(id: row.parent, seenAt: 500)
            try await activity.appendTags(toActivity: row.parent, ["migrated"])
        }

        let blockTime = Self.nowSeconds - 60
        let events = [
            Self.confirmed(rows[0].parent, sent: 100_000, received: 59700, fee: 300, at: blockTime, history: true),
            Self.confirmed(rows[0].child, sent: 59700, received: 57000, fee: 2700, at: blockTime, history: true),
            Self.confirmed(rows[1].parent, at: blockTime, history: true),
            Self.confirmed(rows[1].child, sent: 50000, received: 47300, fee: 2700, at: blockTime, history: true),
        ]
        // Read twice, as after an app that died
        wallet.acknowledgeError = OnchainWalletError.Persistence(reason: "died")
        do {
            try await apply(events)
            XCTFail("the drain did not fail")
        } catch {}
        wallet.acknowledgeError = nil
        try await pump.drain(wallet, walletIndex: 0)

        let count = try await onchainCount()
        XCTAssertEqual(count, 2)
        for row in rows {
            let parentActivity = try await activity.getOnchainActivityByTxId(txid: row.parent)
            XCTAssertNil(parentActivity, row.name)
            let entry = try await stored(row.child)
            XCTAssertEqual(entry.id, row.parent, row.name)
            XCTAssertEqual(entry.txType, row.type, row.name)
            XCTAssertEqual(entry.value, row.value, row.name)
            XCTAssertEqual(entry.fee, 2700, row.name)
            XCTAssertEqual(entry.feeRate, 9, row.name)
            XCTAssertEqual(entry.address, "bcrt1qstored", row.name)
            XCTAssertEqual(entry.timestamp, 500, row.name)
            XCTAssertEqual(entry.seenAt, 500, row.name)
            XCTAssertTrue(entry.confirmed && entry.isBoosted && entry.doesExist, row.name)
            let tags = try await activity.tags(forActivity: row.parent)
            XCTAssertEqual(tags, ["migrated"], row.name)
        }
        XCTAssertTrue(notices.all.isEmpty)
    }

    func testTheActivitiesOfAChannelKeepWhatTheAppStoredAndAreNotAnnounced() async throws {
        let opening = Self.txid(50)
        let closing = Self.txid(51)
        // A transfer to Spending: the app stored what went into the channel, which is more than left the wallet net
        _ = await activity.createSentOnchainActivityFromSendResult(
            txid: opening, address: "bcrt1qfunding", amount: 100_000, fee: 400, feeRate: 4, isTransfer: true, feeIsExact: true
        )
        await activity.markOnchainActivityAsTransfer(txId: opening, channelId: "channel-a")
        // The close that paid the wallet back, never announced
        try await storeAsReleased(Self.ldkPayment(closing, received: 90000, updatedAt: Self.nowSeconds - 900), received: 90000)
        await activity.markOnchainActivityAsTransfer(txId: closing, channelId: "channel-a")
        let openingBefore = try await stored(opening)
        let closingBefore = try await stored(closing)
        XCTAssertNil(closingBefore.seenAt)

        let blockTime = Self.nowSeconds - 60
        try await apply([
            Self.confirmed(opening, sent: 100_400, received: 0, fee: 400, at: blockTime),
            Self.received(closing, received: 90000),
            Self.confirmed(closing, received: 90000, at: blockTime),
        ])

        let openingAfter = try await stored(opening)
        XCTAssertEqual([openingAfter.value, openingAfter.fee, openingAfter.feeRate], [100_000, 400, 4])
        XCTAssertTrue(openingAfter.isTransfer)
        XCTAssertEqual(openingAfter.channelId, "channel-a")
        XCTAssertEqual(openingAfter.address, "bcrt1qfunding")
        let closingAfter = try await stored(closing)
        XCTAssertTrue(closingAfter.isTransfer)
        XCTAssertEqual(closingAfter.channelId, "channel-a")
        XCTAssertEqual(closingAfter.value, 90000)
        XCTAssertEqual(closingAfter.txType, .received)
        // In a block and not announced: marked as never news
        XCTAssertNotNil(closingAfter.seenAt)
        XCTAssertEqual(openingAfter.id, openingBefore.id)
        XCTAssertEqual(closingAfter.id, closingBefore.id)
        XCTAssertTrue(notices.all.isEmpty)
    }

    func testATransactionThatClosesAChannelOnRecordIsMarkedAndNotAnnounced() async throws {
        let funding = Self.txid(60)
        try await activity.upsertClosedChannel(ClosedChannelDetails(
            channelId: "channel-b", counterpartyNodeId: "02aa", fundingTxoTxid: funding, fundingTxoIndex: 1, channelValueSats: 100_000,
            closedAt: Self.nowSeconds - 100, outboundCapacityMsat: 0, inboundCapacityMsat: 0, counterpartyUnspendablePunishmentReserve: 0,
            unspendablePunishmentReserve: 0, forwardingFeeProportionalMillionths: 0, forwardingFeeBaseMsat: 0, channelName: "",
            channelClosureReason: "CounterpartyForceClosed"
        ))
        let closing = Self.txid(61)
        let other = Self.txid(62)
        let spendsFunding = BitkitCore.TxInput(txid: funding, vout: 1, scriptsig: "", witness: [], sequence: 0)
        let spendsOther = BitkitCore.TxInput(txid: funding, vout: 0, scriptsig: "", witness: [], sequence: 0)

        try await apply([Self.received(closing, received: 90000, inputs: [spendsFunding]), Self.received(other, inputs: [spendsOther])])

        let closed = try await stored(closing)
        XCTAssertTrue(closed.isTransfer)
        XCTAssertEqual(closed.channelId, "channel-b")
        XCTAssertNil(closed.seenAt)
        let plain = try await stored(other)
        XCTAssertFalse(plain.isTransfer)
        XCTAssertEqual(notices.all, [.received(txid: other, sats: 50000)])
    }

    // MARK: - Contacts

    func testTheContactOfAnAddressIsSetOnceAndAContactTheUserRemovedStaysRemoved() async throws {
        let contact = "pubky" + String(repeating: "y", count: 52)
        let lookups = Counter()
        activity.setPrivatePaykitContactResolvers(invoice: nil, onchainAddresses: { address, outputs in
            lookups.add()
            return address == Self.ours && outputs == [Self.ours] ? contact : nil
        })
        let first = Self.txid(70)
        let second = Self.txid(71)

        try await apply([Self.received(first), Self.received(second), Self.received(Self.txid(72), sent: 9000, received: 0, fee: 200, own: true)])
        var payment = try await stored(first)
        XCTAssertEqual(payment.contact, contact)
        XCTAssertEqual(lookups.value, 2)

        // Set: the next event asks nobody
        try await apply([Self.confirmed(first)])
        XCTAssertEqual(lookups.value, 2)

        // Removed by the user: the next event does not bring it back
        let removed = try await stored(second)
        try await activity.setContact(nil, forActivity: removed.id)
        try await apply([Self.confirmed(second)])
        payment = try await stored(second)
        XCTAssertNil(payment.contact)
    }

    // MARK: - What the user sees of a reorganisation, a drop and a replacement

    func testAReorganisationADropAndAReplacementShowInTheActivity() async throws {
        let reorged = Self.txid(80)
        let dropped = Self.txid(81)
        let replaced = Self.txid(82)
        let replacement = Self.txid(83)
        try await apply([Self.received(reorged), Self.confirmed(reorged), Self.received(dropped), Self.received(replaced, received: 30000)])
        let old = try await stored(replaced)
        try await activity.appendTags(toActivity: old.id, ["gift"])
        notices.clear()

        try await apply([
            Self.received(replacement, received: 30000),
            Self.event(reorged, .reorged),
            Self.event(replaced, .replaced(conflicts: [replacement])),
            Self.event(dropped, .evicted),
        ])

        var payment = try await stored(reorged)
        XCTAssertFalse(payment.confirmed)
        XCTAssertNil(payment.confirmTimestamp)
        XCTAssertTrue(payment.doesExist)
        payment = try await stored(dropped)
        XCTAssertFalse(payment.doesExist)
        payment = try await stored(replaced)
        XCTAssertFalse(payment.doesExist)
        payment = try await stored(replacement)
        XCTAssertTrue(payment.doesExist && payment.isBoosted)
        XCTAssertEqual(payment.boostTxIds, [replaced])
        let tags = try await activity.tags(forActivity: payment.id)
        XCTAssertEqual(tags, ["gift"])
        let boostIds = await activity.getTxIdsInBoostTxIds()
        XCTAssertEqual(boostIds, [replaced])
        // The replacement has the value of the payment that was announced, so it is not announced again
        XCTAssertEqual(
            notices.all, [.unconfirmed(txid: reorged), .receivedReplaced(txid: replaced), .removed(txid: dropped)]
        )

        // Back in the mempool and in a block: shown as it was, announced no second time
        try await apply([Self.received(dropped), Self.confirmed(reorged)])
        payment = try await stored(dropped)
        XCTAssertTrue(payment.doesExist)
        payment = try await stored(reorged)
        XCTAssertTrue(payment.confirmed)
        XCTAssertEqual(notices.all.count, 3)
    }

    // MARK: - Activities the wallet does not list

    func testAPendingActivityTheWalletDoesNotListIsHiddenKeepsItsTagsAndComesBackWithItsEvent() async throws {
        let gone = Self.txid(95)
        let listed = Self.txid(96)
        let confirmed = Self.txid(97)
        let transfer = Self.txid(98)
        // Written by a released version, with ldk-node's ids
        try await storeAsReleased(Self.ldkPayment(gone, updatedAt: Self.nowSeconds - 500))
        try await storeAsReleased(Self.ldkPayment(listed, updatedAt: Self.nowSeconds - 500))
        try await storeAsReleased(Self.ldkPayment(confirmed, confirmedAt: Self.nowSeconds - 400, updatedAt: Self.nowSeconds - 500))
        _ = await activity.createSentOnchainActivityFromSendResult(
            txid: transfer, address: "bcrt1qfunding", amount: 100_000, fee: 400, feeRate: 4, isTransfer: true, feeIsExact: true
        )
        let hardware = OnchainActivity(
            walletId: "trezor:wallet", id: Self.txid(99), txType: .received, txId: Self.txid(99), value: 777, fee: 0, feeRate: 1,
            address: "bcrt1qhardware", confirmed: false, timestamp: 1000, isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true,
            confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: 1000, updatedAt: 1000, seenAt: nil
        )
        try await activity.insert(.onchain(hardware))
        let before = try await stored(gone)
        XCTAssertEqual(before.id, Self.ldkPaymentId(gone))
        try await activity.appendTags(toActivity: before.id, ["rent"])
        wallet.listedTxids = [listed, confirmed]

        // The activities are older than the list in the app; here they were made this second
        var environment = OnchainEventPumpEnvironment.live
        environment.sparkWithdrawalTxids = { [] }
        environment.sparkDepositTxids = { [] }
        environment.now = { Date().addingTimeInterval(10) }
        let later = OnchainEventPump(environment: environment)
        let hidden = try await later.hideUnlisted(wallet)

        XCTAssertEqual(hidden, [gone])
        var after = try await stored(gone)
        var expected = before
        expected.doesExist = false
        XCTAssertEqual(Self.comparable(after), Self.comparable(expected))
        var tags = try await activity.tags(forActivity: after.id)
        XCTAssertEqual(tags, ["rent"])
        for kept in [listed, confirmed, transfer] {
            let other = try await stored(kept)
            XCTAssertTrue(other.doesExist, kept)
        }
        let found = try await activity.getOnchainActivityByTxId(txid: Self.txid(99), walletId: "trezor:wallet")
        XCTAssertEqual(found?.doesExist, true)
        XCTAssertTrue(notices.all.isEmpty)

        // bitkit-core sets it back when the transaction is listed after all
        try await apply([Self.received(gone, history: true)])
        after = try await stored(gone)
        XCTAssertTrue(after.doesExist)
        XCTAssertEqual(after.id, before.id)
        tags = try await activity.tags(forActivity: after.id)
        XCTAssertEqual(tags, ["rent"])
    }

    /// What a restore costs: every confirmed incoming payment the scan finds is applied and marked as seen, the mark
    /// one write per activity. The time goes to the log; the bound only catches a change of order of magnitude.
    func testARestoreWithFiveThousandReceiptsIsAppliedAndMarked() async throws {
        let count = 5000
        let events = (0 ..< count).map { Self.confirmed(Self.txid(100_000 + $0), history: true) }
        let started = Date()

        let result = try await apply(events)

        let seconds = Date().timeIntervalSince(started)
        print("OnchainEventActivityTests: applied and marked \(count) receipts in \(String(format: "%.2f", seconds)) s")
        XCTAssertEqual(result.applied, count)
        XCTAssertLessThan(seconds, 120)
        XCTAssertTrue(notices.all.isEmpty)
        for index in [0, 999, 1000, count - 1] {
            let marked = try await stored(Self.txid(100_000 + index))
            XCTAssertNotNil(marked.seenAt, "\(index)")
        }
    }

    func testOneActivityThatIsGoneDoesNotKeepTheOthersFromBeingMarked() async throws {
        try await apply([Self.received(Self.txid(81), history: true), Self.received(Self.txid(82), history: true)])
        let first = try await stored(Self.txid(81))
        let second = try await stored(Self.txid(82))
        var gone = first
        gone.id = Self.txid(83)

        do {
            try await activity.markAnnounced([gone, first, second])
            XCTFail("the missing activity was not reported")
        } catch {}

        let firstAfter = try await stored(Self.txid(81))
        let secondAfter = try await stored(Self.txid(82))
        XCTAssertNotNil(firstAfter.seenAt)
        XCTAssertNotNil(secondAfter.seenAt)
    }

    func testTheProofOfAWriteLeavesTheTransactionDetailsAsTheyWere() async throws {
        let all = { try await ServiceQueue.background(.core) { try BitkitCore.getAllTransactionDetails() } }
        let txid = Self.txid(84)
        let evicted = OnchainWalletEvent(id: 0, txid: Self.txid(85), own: false, history: false, kind: .evicted)
        // Not stored: a row is written and deleted again, for an event with a transaction and for one without
        try await activity.writeTransactionDetailsAgain(of: Self.received(txid), walletId: WalletScope.default)
        try await activity.writeTransactionDetailsAgain(of: evicted, walletId: WalletScope.default)
        var rows = try await all()
        XCTAssertEqual(rows, [])

        // Stored: written again as it is, not from the event, and no other row comes or goes
        try await apply([Self.received(txid)])
        let stored = try await all()
        XCTAssertEqual(stored.map(\.txId), [txid])
        try await activity.writeTransactionDetailsAgain(of: Self.confirmed(txid, received: 1), walletId: WalletScope.default)
        try await activity.writeTransactionDetailsAgain(of: evicted, walletId: WalletScope.default)
        rows = try await all()
        XCTAssertEqual(rows, stored)
    }

    func testADetailsRowWithoutInputsAndOutputsCountsAsMissing() async throws {
        // What the proof of a write leaves when the app dies between its write and its delete
        let txid = Self.txid(86)
        let left = BitkitCore.TransactionDetails(walletId: WalletScope.default, txId: txid, amountSats: 0, inputs: [], outputs: [])
        try await ServiceQueue.background(.core) { try BitkitCore.upsertTransactionDetails(detailsList: [left]) }

        let found = try await activity.getTransactionDetails(txid: txid)
        XCTAssertNil(found)

        // The next proof for the transaction takes it for missing as well, and removes it
        let evicted = OnchainWalletEvent(id: 0, txid: txid, own: false, history: false, kind: .evicted)
        try await activity.writeTransactionDetailsAgain(of: evicted, walletId: WalletScope.default)
        let gone = try await ServiceQueue.background(.core) { try BitkitCore.getTransactionDetails(walletId: WalletScope.default, txId: txid) }
        XCTAssertNil(gone)

        // The apply of the transaction writes the real row
        try await apply([Self.received(txid)])
        let stored = try await activity.getTransactionDetails(txid: txid)
        XCTAssertEqual(stored?.outputs.isEmpty, false)
        let ofAnotherWallet = try await activity.getTransactionDetails(txid: txid, walletId: "hardware-wallet")
        XCTAssertNil(ofAnotherWallet)
    }

    func testAnEventBitkitCoreRefusesIsNotGivenUpWhileNothingCanBeWritten() async throws {
        // A blank wallet id is the one thing besides a database error that fails the call, and it fails every write
        var environment = OnchainEventPumpEnvironment.live
        let failures = FailureBox()
        environment.walletId = { " " }
        environment.loadFailures = { _ in failures.value }
        environment.saveFailures = {
            failures.value = $1
            return true
        }
        let broken = OnchainEventPump(environment: environment)
        wallet.addEvents([Self.received(Self.txid(90))])

        for _ in 0 ..< 5 {
            do {
                try await broken.drain(wallet, walletIndex: 0)
                XCTFail("the drain did not fail")
            } catch {}
        }

        XCTAssertEqual(wallet.pendingEvents.count, 1)
        XCTAssertEqual(failures.value, OnchainEventFailures())
        // The wallet's own pump then applies it
        try await pump.drain(wallet, walletIndex: 0)
        XCTAssertEqual(notices.all, [.received(txid: Self.txid(90), sats: 50000)])
    }
}

private final class NoticeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [OnchainEventNotice] = []

    var all: [OnchainEventNotice] {
        lock.withLock { stored }
    }

    func add(_ notice: OnchainEventNotice) {
        lock.withLock { stored.append(notice) }
    }

    func clear() {
        lock.withLock { stored.removeAll() }
    }
}

private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = OnchainEventFailures()

    var value: OnchainEventFailures {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func add() {
        lock.withLock { count += 1 }
    }
}
