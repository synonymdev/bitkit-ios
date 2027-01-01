@testable import Bitkit
import BitkitCore
import XCTest

/// `OnchainEventPump` on stand-ins for the wallet and the activity database: order, repeats, an app that dies, an
/// event that fails, and who is told what. `OnchainEventActivityTests` runs the same pump on bitkit-core's database.
final class OnchainEventPumpTests: XCTestCase {
    private var activities: FakeActivityStore!
    private var wallet: FakeOnchainWallet!
    private var pump: OnchainEventPump!

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let recentBlock = UInt64(now.timeIntervalSince1970) - 600
    private static let oldBlock = UInt64(now.timeIntervalSince1970) - 2 * 3600

    override func setUpWithError() throws {
        activities = FakeActivityStore(now: Self.now)
        wallet = FakeOnchainWallet(name: "wallet", log: CallLog())
        pump = OnchainEventPump(environment: activities.environment)
    }

    @discardableResult
    private func drain(historyHeight: UInt32? = nil, owesRestoreLook: Bool = false) async throws -> OnchainEventDrainResult {
        await pump.setEffects(activities.effects)
        return try await pump.drain(wallet, walletIndex: 0, historyHeight: historyHeight, owesRestoreLook: owesRestoreLook)
    }

    /// As a new start of the app: what the pump kept in memory is gone.
    private func restart() {
        pump = OnchainEventPump(environment: activities.environment)
    }

    private func drainFails(file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await drain()
            XCTFail("the drain did not fail", file: file, line: line)
        } catch {}
    }

    // MARK: - Events

    static func txid(_ number: Int) -> String {
        String(format: "%064x", number)
    }

    static func address(_ number: Int) -> String {
        "bcrt1qaddress\(number)"
    }

    static func transaction(
        _ number: Int, _ amountSats: Int64, feeSats: UInt64? = nil, inputs: [TxInput] = [], extraOutputs: [String] = []
    ) -> OnchainEventTransaction {
        let outputs = ([address(number)] + extraOutputs).enumerated().map {
            TxOutput(scriptpubkey: "", scriptpubkeyType: "p2wpkh", scriptpubkeyAddress: $1, value: abs(amountSats), n: UInt32($0))
        }
        return OnchainEventTransaction(
            amountSats: amountSats, feeSats: feeSats, feeRate: nil, address: address(number),
            firstSeen: UInt64(now.timeIntervalSince1970) - 30, inputs: inputs, outputs: outputs
        )
    }

    static func received(
        _ number: Int, _ amountSats: Int64 = 50000, own: Bool = false, history: Bool = false, inputs: [TxInput] = [], extraOutputs: [String] = []
    ) -> OnchainWalletEvent {
        let transaction = transaction(number, amountSats, inputs: inputs, extraOutputs: extraOutputs)
        return OnchainWalletEvent(id: 0, txid: txid(number), own: own, history: history, kind: .received(transaction: transaction))
    }

    static func confirmed(
        _ number: Int, _ amountSats: Int64 = 50000, blockTime: UInt64 = recentBlock, height: UInt32 = 100, own: Bool = false,
        history: Bool = false
    ) -> OnchainWalletEvent {
        OnchainWalletEvent(
            id: 0, txid: txid(number), own: own, history: history,
            kind: .confirmed(transaction: transaction(number, amountSats), blockHash: "00", blockHeight: height, blockTime: blockTime)
        )
    }

    static func replaced(_ number: Int, by conflicts: [Int], own: Bool = false) -> OnchainWalletEvent {
        OnchainWalletEvent(id: 0, txid: txid(number), own: own, history: false, kind: .replaced(conflicts: conflicts.map(txid)))
    }

    static func reorged(_ number: Int) -> OnchainWalletEvent {
        OnchainWalletEvent(id: 0, txid: txid(number), own: false, history: false, kind: .reorged)
    }

    static func evicted(_ number: Int, own: Bool = false) -> OnchainWalletEvent {
        OnchainWalletEvent(id: 0, txid: txid(number), own: own, history: false, kind: .evicted)
    }

    private func received(_ number: Int, sats: UInt64 = 50000) -> OnchainEventNotice {
        .received(txid: Self.txid(number), sats: sats)
    }

    // MARK: - Order

    func testEventsAreAppliedInTheOrderTheyWereReadAndAcknowledgedUpToTheLast() async throws {
        wallet.addEvents([Self.received(1), Self.received(2, -3000, own: true), Self.confirmed(1)])

        let result = try await drain()

        XCTAssertEqual(result, OnchainEventDrainResult(applied: 3, skippedTxids: []))
        XCTAssertEqual(activities.applyCalls, [[1, 2, 3]])
        XCTAssertEqual(activities.walletIds, ["bitkit"])
        XCTAssertEqual(wallet.eventCalls, ["list 3", "acknowledge 3", "list 0"])
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
        XCTAssertEqual(activities.activity(1)?.confirmed, true)
    }

    func testMoreEventsThanOneReadHoldsAreDrainedInOrder() async throws {
        wallet.addEvents((1 ... 2500).map { Self.received($0, history: true) })

        let result = try await drain()

        XCTAssertEqual(result.applied, 2500)
        XCTAssertEqual(activities.applyCalls.map(\.count), [1000, 1000, 500])
        XCTAssertEqual(activities.applyCalls.flatMap { $0 }, Array(1 ... 2500))
        XCTAssertEqual(wallet.eventCalls.filter { $0.hasPrefix("acknowledge") }, ["acknowledge 1000", "acknowledge 2000", "acknowledge 2500"])
        XCTAssertEqual(activities.count, 2500)
        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAWalletWithoutEventsIsReadOnceAndNothingIsWritten() async throws {
        let result = try await drain()

        XCTAssertEqual(result, OnchainEventDrainResult())
        XCTAssertEqual(wallet.eventCalls, ["list 0"])
        XCTAssertTrue(activities.applyCalls.isEmpty)
    }

    func testTwoDrainsAtOnceApplyEachEventOnce() async throws {
        wallet.addEvents([Self.received(1)])
        let hold = Hold()
        wallet.acknowledgeHold = hold
        await pump.setEffects(activities.effects)

        // The first has applied the event and not acknowledged it when the second starts
        let pump = try XCTUnwrap(pump)
        let wallet = try XCTUnwrap(wallet)
        let first = Task { try await pump.drain(wallet, walletIndex: 0) }
        await hold.waitUntilReached()
        wallet.acknowledgeHold = nil
        let second = Task { try await pump.drain(wallet, walletIndex: 0) }
        try await Task.sleep(nanoseconds: 100_000_000)
        hold.release()
        let applied = try await first.value.applied + second.value.applied

        XCTAssertEqual(applied, 1)
        XCTAssertEqual(activities.applyCalls, [[1]])
        XCTAssertEqual(activities.notices, [received(1)])
    }

    // MARK: - An app that dies

    func testAnAppThatDiedBeforeTheAcknowledgementAppliesAgainWithoutASecondActivityNoticeOrContact() async throws {
        activities.contacts[Self.address(1)] = "pubkycontact"
        wallet.addEvents([Self.received(1)])
        wallet.acknowledgeError = OnchainWalletError.Persistence(reason: "died")

        await drainFails()
        XCTAssertEqual(wallet.pendingEvents.count, 1)
        XCTAssertEqual(activities.notices, [received(1)])

        wallet.acknowledgeError = nil
        let result = try await drain()

        XCTAssertEqual(result.applied, 1)
        XCTAssertEqual(activities.applyCalls, [[1], [1]])
        XCTAssertEqual(activities.count, 1)
        XCTAssertEqual(activities.notices, [received(1)])
        XCTAssertEqual(activities.markedSeen, [Self.txid(1)])
        XCTAssertEqual(activities.contactLookups, [Self.txid(1)])
        XCTAssertEqual(activities.activity(1)?.contact, "pubkycontact")
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
    }

    func testAnAppThatDiedBetweenTheActivityAndTheNoticeStillAnnouncesThePayment() async throws {
        wallet.addEvents([Self.received(1)])
        // The app died after bitkit-core stored the activity: the event is read again and makes no activity
        try activities.apply(wallet.pendingEvents)

        try await drain()

        XCTAssertEqual(activities.createdIds, [[Self.txid(1)], []])
        XCTAssertEqual(activities.notices, [received(1)])
    }

    func testAnAppThatDiedBetweenTheRecordAndTheNoticeGivesNone() async throws {
        wallet.addEvents([Self.received(1)])
        try activities.apply(wallet.pendingEvents)
        activities.update(1) { $0.seenAt = 5 }

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertTrue(activities.markedSeen.isEmpty)
    }

    func testAPaymentWhoseRecordCannotBeWrittenIsNotAnnounced() async throws {
        activities.markSeenError = FakeFailure()
        wallet.addEvents([Self.received(1)])

        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertTrue(wallet.pendingEvents.isEmpty)

        // It is told when it confirms in a new block: nothing says that it was announced
        activities.markSeenError = nil
        wallet.addEvents([Self.confirmed(1, blockTime: Self.recentBlock)])
        try await drain()
        XCTAssertEqual(activities.notices, [received(1)])
    }

    func testTheOtherNoticesAreGivenAfterTheAcknowledgement() async throws {
        wallet.addEvents([Self.received(1, history: true), Self.received(2, -4000, history: true), Self.confirmed(3, history: true)])
        try await drain()
        wallet.addEvents([Self.evicted(1), Self.replaced(2, by: [9]), Self.reorged(3)])
        wallet.acknowledgeError = OnchainWalletError.Persistence(reason: "died")

        await drainFails()
        XCTAssertTrue(activities.notices.isEmpty)

        wallet.acknowledgeError = nil
        try await drain()
        XCTAssertEqual(
            activities.notices, [.removed(txid: Self.txid(1)), .sentReplaced(txid: Self.txid(2)), .unconfirmed(txid: Self.txid(3))]
        )
        XCTAssertEqual(activities.unlisted, [1, 2, 3, 1, 2, 3].map(Self.txid))
    }

    // MARK: - An event that fails

    func testAnEventThatAlwaysFailsIsGivenUpAtTheThirdLaunchAndWrittenDown() async throws {
        wallet.addEvents([Self.received(1), Self.received(2), Self.received(3), Self.confirmed(1)])
        activities.poison = [Self.txid(2)]

        // The event before it is done, the ones behind it wait for it
        await drainFails()
        XCTAssertEqual(wallet.pendingEvents.map(\.id), [2, 3, 4])
        XCTAssertNotNil(activities.activity(1))
        XCTAssertNil(activities.activity(3))
        XCTAssertEqual(activities.failures[0]?.failing, .init(id: 2, txid: Self.txid(2), attempts: 1))

        restart()
        await drainFails()
        XCTAssertEqual(wallet.pendingEvents.map(\.id), [2, 3, 4])
        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 2)

        restart()
        let result = try await drain()

        XCTAssertEqual(result, OnchainEventDrainResult(applied: 2, skippedTxids: [Self.txid(2)]))
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
        XCTAssertNotNil(activities.activity(3))
        XCTAssertEqual(activities.activity(1)?.confirmed, true)
        XCTAssertNil(activities.activity(2))
        let failures = try XCTUnwrap(activities.failures[0])
        XCTAssertNil(failures.failing)
        XCTAssertEqual(failures.skipped.map(\.id), [2])
        XCTAssertEqual(failures.skipped.first?.txid, Self.txid(2))
        XCTAssertEqual(failures.skipped.first?.kind, "received")
        XCTAssertEqual(failures.skipped.first?.at, UInt64(Self.now.timeIntervalSince1970))
        XCTAssertEqual(activities.notices, [received(1), received(3)])
    }

    func testTheFailureCountSurvivesARestart() async throws {
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]
        await drainFails()
        restart()
        await drainFails()

        restart()
        let result = try await drain()

        XCTAssertEqual(result.skippedTxids, [Self.txid(1)])
    }

    func testADatabaseThatTakesNoWriteGivesUpNoEvent() async throws {
        wallet.addEvents([Self.received(1), Self.received(2)])
        activities.isDatabaseDown = true

        for _ in 0 ..< 6 {
            await drainFails()
        }
        XCTAssertEqual(wallet.pendingEvents.map(\.id), [1, 2])
        XCTAssertNil(activities.failures[0])

        activities.isDatabaseDown = false
        let result = try await drain()
        XCTAssertEqual(result, OnchainEventDrainResult(applied: 2, skippedTxids: []))
        XCTAssertEqual(activities.notices, [received(1), received(2)])
    }

    func testAnApplyWithoutEventsIsNoProofThatTheDatabaseWrites() async throws {
        activities.isDatabaseDown = true
        try activities.apply([], walletId: "bitkit")

        wallet.addEvents([Self.received(1)])
        for _ in 0 ..< 4 {
            await drainFails()
        }
        XCTAssertGreaterThan(activities.detailWrites, 0)
        XCTAssertNil(activities.failures[0])
    }

    func testAnEventWithoutATransactionOfItsOwnIsCountedToo() async {
        // Nothing was applied before it: the proof is a details row written again, whatever the kind of event
        wallet.addEvents([Self.evicted(1)])
        activities.poison = [Self.txid(1)]

        await drainFails()

        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 1)
        XCTAssertEqual(activities.detailWrites, 1)
    }

    func testAnEventAppliedBeforeItIsNoProofThatTheDatabaseWrites() async {
        // On a full disk an event for a transaction without an activity is applied: bitkit-core writes nothing for it
        activities.isDatabaseDown = true
        wallet.addEvents([Self.evicted(9), Self.received(1)])

        for _ in 0 ..< 3 {
            await drainFails()
            restart()
        }

        XCTAssertEqual(wallet.pendingEvents.map(\.id), [2])
        XCTAssertNil(activities.failures[0])
        XCTAssertEqual(activities.detailWrites, 3)
    }

    func testAnEventAfterOneThatWasAppliedIsCountedByTheSameProof() async {
        wallet.addEvents([Self.received(2), Self.evicted(1)])
        activities.poison = [Self.txid(1)]

        await drainFails()

        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 1)
        XCTAssertEqual(activities.detailWrites, 1)
    }

    func testAnEventIsCountedAgainAfterADayOfTheSameLaunch() async {
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]
        await drainFails()
        // The wall clock, which the user can set, is not what counts
        activities.now += 3 * OnchainEventPump.countAgainAfter
        activities.elapsed += OnchainEventPump.countAgainAfter - 1
        await drainFails()
        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 1)

        activities.elapsed += 1
        await drainFails()
        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 2)
    }

    func testAFirstAttemptWhoseRecordCannotBeWrittenIsCountedLaterInTheSameLaunch() async {
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]
        activities.failuresCannotBeSaved = true
        await drainFails()
        XCTAssertNil(activities.failures[0])

        // Not remembered as counted: the launch still has its one count
        activities.failuresCannotBeSaved = false
        await drainFails()
        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 1)
    }

    func testAnAttemptWhoseRecordCannotBeWrittenIsNotCountedAndGivesNothingUp() async throws {
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]
        await drainFails()
        restart()
        await drainFails()
        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 2)

        // The third attempt would give it up, and its entry cannot be written
        activities.failuresCannotBeSaved = true
        restart()
        await drainFails()
        await drainFails()
        XCTAssertEqual(wallet.pendingEvents.map(\.id), [1])
        XCTAssertEqual(activities.failures[0]?.skipped, [])

        // Not held against the launch: with the record back the same launch gives it up
        activities.failuresCannotBeSaved = false
        let result = try await drain()
        XCTAssertEqual(result.skippedTxids, [Self.txid(1)])
        XCTAssertEqual(activities.failures[0]?.skipped.map(\.id), [1])
    }

    func testOneFailureIsCountedPerAppLaunch() async throws {
        // An app start drains at open, sync and scan: a disk at its limit must not give an event up in one start
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]

        for _ in 0 ..< 5 {
            await drainFails()
        }
        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 1)
        XCTAssertEqual(activities.detailWrites, 1)

        restart()
        await drainFails()
        await drainFails()
        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 2)

        restart()
        let result = try await drain()
        XCTAssertEqual(result.skippedTxids, [Self.txid(1)])
        XCTAssertEqual(activities.detailWrites, 3)
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
    }

    func testAWipedWalletCountsFromTheStartAgainInTheSameLaunch() async throws {
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]
        await drainFails()

        try await pump.forgetFailures(walletIndex: 0)
        XCTAssertEqual(activities.failures[0], OnchainEventFailures())
        await drainFails()

        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 1)
    }

    func testAnAppThatDiedWhileABatchWasAppliedOneByOneDoublesNothing() async throws {
        activities.failsBatchesLargerThanOne = true
        wallet.addEvents([Self.received(1), Self.received(2), Self.received(3)])
        wallet.acknowledgeFailsAfter = 1
        await drainFails()
        XCTAssertEqual(wallet.pendingEvents.map(\.id), [2, 3])
        wallet.acknowledgeFailsAfter = nil

        let result = try await drain()

        XCTAssertEqual(result.applied, 2)
        XCTAssertEqual(activities.notices, [received(1), received(2), received(3)])
        XCTAssertEqual(activities.count, 3)
    }

    func testADrainEndsAfterTheBatchDuringWhichTheWalletWasClosed() async throws {
        wallet.addEvents((1 ... 2500).map { Self.confirmed($0, history: true) })
        let reads = ReadCounter()

        let result = try await pump.drain(wallet, walletIndex: 0) { reads.next() <= 2 }

        XCTAssertEqual(result.applied, 2000)
        XCTAssertEqual(wallet.pendingEvents.count, 500)
    }

    func testWhoeverWaitsForTheTurnWaitsForOneBatchOnly() async throws {
        wallet.addEvents((1 ... 2500).map { Self.confirmed($0, history: true) })
        let hold = Hold()
        wallet.acknowledgeHold = hold

        let pump = try XCTUnwrap(pump)
        let wallet = try XCTUnwrap(wallet)
        let draining = Task { try await pump.drain(wallet, walletIndex: 0) }
        await hold.waitUntilReached()
        let begun = expectation(description: "the second one runs")
        let waiting = Task {
            begun.fulfill()
            try await pump.forgetFailures(walletIndex: 0)
        }
        await fulfillment(of: [begun], timeout: 5)
        try await Task.sleep(nanoseconds: 50_000_000)
        // The second batch waits at its acknowledgement; the waiter got its turn between the two
        wallet.acknowledgeHold = Hold()
        let second = try XCTUnwrap(wallet.acknowledgeHold)
        hold.release()
        try await waiting.value
        XCTAssertTrue(wallet.pendingEvents.count >= 500)
        await second.waitUntilReached()
        wallet.acknowledgeHold = nil
        second.release()
        _ = try await draining.value
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
    }

    func testAnEventThatWorkedAfterAFailureIsNotCountedAgain() async throws {
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]
        await drainFails()
        await drainFails()
        // It works when applied on its own
        activities.poison = []
        activities.failsBatchesLargerThanOne = true
        try await drain()
        XCTAssertNil(activities.failures[0]?.failing)
        XCTAssertNotNil(activities.activity(1))

        // Another event of the store then starts from one
        activities.failsBatchesLargerThanOne = false
        wallet.addEvents([Self.received(2)])
        activities.poison = [Self.txid(2)]
        await drainFails()
        XCTAssertEqual(activities.failures[0]?.failing, .init(id: 2, txid: Self.txid(2), attempts: 1))
    }

    func testTheCountOfAnotherEventIsNotTakenOver() async {
        // Left by a store that was lost: its events were counted from one as well
        var left = OnchainEventFailures()
        left.failing = .init(id: 1, txid: Self.txid(77), attempts: 2)
        _ = activities.environment.saveFailures(0, left)
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]

        await drainFails()

        XCTAssertEqual(activities.failures[0]?.failing, .init(id: 1, txid: Self.txid(1), attempts: 1))
        XCTAssertEqual(wallet.pendingEvents.count, 1)
    }

    func testEventsAppliedOneByOneGiveTheSameActivitiesAndNotices() async throws {
        activities.failsBatchesLargerThanOne = true
        wallet.addEvents([Self.received(1), Self.confirmed(1), Self.received(2, -3000, own: true), Self.evicted(2)])

        let result = try await drain()

        XCTAssertEqual(result.applied, 4)
        XCTAssertEqual(wallet.eventCalls.filter { $0.hasPrefix("acknowledge") }, (1 ... 4).map { "acknowledge \($0)" })
        XCTAssertEqual(activities.notices, [.removed(txid: Self.txid(2)), received(1)])
    }

    func testAWalletThatCannotBeReadFailsTheDrainAndKeepsItsEvents() async throws {
        wallet.addEvents([Self.received(1)])
        wallet.listEventsError = OnchainWalletError.WalletStopped

        await drainFails()

        XCTAssertTrue(activities.applyCalls.isEmpty)
        wallet.listEventsError = nil
        try await drain()
        XCTAssertEqual(activities.notices, [received(1)])
    }

    // MARK: - Who is told

    func testAnIncomingPaymentIsAnnouncedOnceWithTheAmountOfTheEvent() async throws {
        wallet.addEvents([Self.received(1, 12345)])
        try await drain()
        wallet.addEvents([Self.confirmed(1, 12345)])
        try await drain()

        XCTAssertEqual(activities.notices, [received(1, sats: 12345)])
        XCTAssertNotNil(activities.activity(1)?.seenAt)
    }

    func testAnOwnPaymentAndItsChangeAreNotAnnounced() async throws {
        wallet.addEvents([Self.received(1, -3000, own: true), Self.confirmed(1, -3000), Self.received(2, 700, own: true)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertTrue(activities.markedSeen.isEmpty)
    }

    func testAnAmountOfNothingOrLessIsNotAnnounced() async throws {
        wallet.addEvents([Self.received(1, 0), Self.received(2, -1), Self.confirmed(3, 0)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testTheSmallestAmountIsAnnounced() async throws {
        wallet.addEvents([Self.received(1, 1)])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1, sats: 1)])
    }

    func testARestoreOrTheFirstScanAfterAnUpdateAnnouncesNothing() async throws {
        // What a released version stored: one payment the user was told about, one it was not
        activities.insert(1, seenAt: 100, confirmed: true)
        activities.insert(2, seenAt: nil, confirmed: true)
        let scan = (1 ... 300).map { $0 % 3 == 0 ? Self.received($0, history: true) : Self.confirmed($0, blockTime: Self.recentBlock, history: true) }
        wallet.addEvents(scan)

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertEqual(activities.count, 300)
        XCTAssertEqual(activities.activity(1)?.seenAt, 100)
        // What the scan found in a block is never news later, and that is stored in one write
        XCTAssertNotNil(activities.activity(2)?.seenAt)
        XCTAssertEqual(activities.markedSeen.count, 199)
        XCTAssertEqual(activities.markSeenCalls, 1)
        // What it found unconfirmed can still be announced when it confirms
        XCTAssertNil(activities.activity(3)?.seenAt)
        XCTAssertEqual(activities.sparkReads, 1)
    }

    func testAPaymentThatArrivedDuringTheFirstScanIsAnnouncedWhenItConfirms() async throws {
        // The scan found it unconfirmed and cannot tell it from an old one
        wallet.addEvents([Self.received(1, history: true)])
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)

        wallet.addEvents([Self.confirmed(1, blockTime: Self.recentBlock)])
        try await drain()

        XCTAssertEqual(activities.notices, [received(1)])
    }

    func testAPaymentOfTheFirstScanThatConfirmedLongAgoWhenTheAppNextSyncsStaysSilent() async throws {
        wallet.addEvents([Self.received(1, history: true)])
        try await drain()
        wallet.addEvents([Self.confirmed(1, blockTime: Self.oldBlock)])
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertNotNil(activities.activity(1)?.seenAt)

        // For good: a later block of the same payment is no news either
        wallet.addEvents([Self.reorged(1)])
        try await drain()
        wallet.addEvents([Self.confirmed(1, blockTime: Self.recentBlock)])
        try await drain()
        XCTAssertEqual(activities.notices, [.unconfirmed(txid: Self.txid(1))])
    }

    func testAnOldBlockStaysSilentWhenTheEventIsReadAgain() async throws {
        wallet.addEvents([Self.confirmed(1, blockTime: Self.oldBlock)])
        wallet.acknowledgeError = OnchainWalletError.Persistence(reason: "died")
        await drainFails()
        XCTAssertTrue(activities.notices.isEmpty)
        wallet.acknowledgeError = nil

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAnOldBlockStaysSilentWhenTheAppDiedAfterTheApply() async throws {
        wallet.addEvents([Self.confirmed(1, blockTime: Self.oldBlock)])
        try activities.apply(wallet.pendingEvents)

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testANewBlockIsAnnouncedOnceWhenTheEventIsReadAgain() async throws {
        wallet.addEvents([Self.confirmed(1, blockTime: Self.recentBlock)])
        wallet.acknowledgeError = OnchainWalletError.Persistence(reason: "died")
        await drainFails()
        wallet.acknowledgeError = nil

        try await drain()

        XCTAssertEqual(activities.notices, [received(1)])
    }

    func testASilentPaymentStaysSilentWhenItsBlockChangesWithoutAReorgedEvent() async throws {
        // Core tells a change of block as `Confirmed` when one sync sees both
        wallet.addEvents([Self.confirmed(1, history: true), Self.confirmed(2, blockTime: Self.oldBlock)])
        try await drain()
        wallet.addEvents([Self.confirmed(1, blockTime: Self.recentBlock), Self.confirmed(2, blockTime: Self.recentBlock)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAPaymentThatArrivesAfterTheFirstScanIsAnnouncedAtOnce() async throws {
        wallet.addEvents((1 ... 20).map { Self.confirmed($0, history: true) } + [Self.received(21)])

        try await drain()

        XCTAssertEqual(activities.notices, [received(21)])
    }

    func testAPaymentFirstSeenInABlockIsAnnouncedOnlyWhileTheBlockIsNew() async throws {
        let hour = UInt64(OnchainEventRules.maxConfirmedAge)
        let now = UInt64(Self.now.timeIntervalSince1970)
        wallet.addEvents([
            Self.confirmed(1, blockTime: now - hour),
            Self.confirmed(2, blockTime: now - hour - 1),
            Self.confirmed(3, blockTime: now + hour),
            Self.confirmed(4, blockTime: now + hour + 1),
        ])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1), received(3)])
        // The silent ones are there, and marked as never news
        XCTAssertNotNil(activities.activity(2)?.seenAt)
        XCTAssertEqual(activities.count, 4)
    }

    func testAnOldBlockSilencesAPaymentThatAFullScanListedUnconfirmedInTheSameRead() async throws {
        wallet.addEvents([Self.received(1, history: true), Self.confirmed(1, blockTime: Self.oldBlock)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAPaymentListedAndConfirmedInOneReadIsAnnouncedByItsFirstEvent() async throws {
        wallet.addEvents([Self.received(1), Self.confirmed(1, blockTime: Self.oldBlock)])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1)])
        XCTAssertEqual(activities.markedSeen, [Self.txid(1)])
    }

    func testAnActivityOfAReleasedVersionThatWasNeverAnnouncedIsAnnouncedWhenItConfirms() async throws {
        activities.insert(1, seenAt: nil, confirmed: false)
        activities.insert(2, seenAt: 77, confirmed: false)
        wallet.addEvents([Self.received(1, history: true), Self.received(2, history: true)])
        try await drain()
        wallet.addEvents([Self.confirmed(1, blockTime: Self.recentBlock), Self.confirmed(2, blockTime: Self.recentBlock)])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1)])
        XCTAssertEqual(activities.activity(2)?.seenAt, 77)
    }

    func testAPaymentAnnouncedByAnyoneElseIsNotAnnouncedAgain() async throws {
        // Whoever announces sets `seenAt`: the app in front, a background run or a notification
        wallet.addEvents([Self.received(1, history: true)])
        try await drain()
        activities.update(1) { $0.seenAt = 42 }
        wallet.addEvents([Self.confirmed(1)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertEqual(activities.activity(1)?.seenAt, 42)
    }

    func testAPaymentThatLeftTheListInTheSameReadIsNotAnnounced() async throws {
        wallet.addEvents([Self.received(1), Self.evicted(1)])

        try await drain()

        XCTAssertEqual(activities.notices, [.removed(txid: Self.txid(1))])
    }

    // MARK: - Replaced, conflicted, dropped, reorganised

    func testAReplacedIncomingPaymentThatWasAnnouncedIsNotAnnouncedAgain() async throws {
        wallet.addEvents([Self.received(1)])
        try await drain()
        // Core tells the replacement first, then what it replaced
        wallet.addEvents([Self.received(2, extraOutputs: [Self.address(1)]), Self.replaced(1, by: [2])])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1), .receivedReplaced(txid: Self.txid(1))])
        XCTAssertEqual(activities.activity(1)?.doesExist, false)
        XCTAssertEqual(activities.activity(2)?.boostTxIds, [Self.txid(1)])
        XCTAssertNotNil(activities.activity(2)?.seenAt)

        // Nor when the replacement confirms
        wallet.addEvents([Self.confirmed(2)])
        try await drain()
        XCTAssertEqual(activities.notices.count, 2)
    }

    func testAReplacementAppliedBeforeItsLinkIsNotAnnouncedAgain() async throws {
        wallet.addEvents([Self.received(1)])
        try await drain()
        // One event per database transaction: the replacement is there before the event that links it
        activities.failsBatchesLargerThanOne = true
        wallet.addEvents([Self.received(2, extraOutputs: [Self.address(1)]), Self.replaced(1, by: [2])])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1), .receivedReplaced(txid: Self.txid(1))])
        XCTAssertNotNil(activities.activity(2)?.seenAt)
    }

    func testAReplacementAReleasedVersionLinkedIsNotAnnouncedWhenItConfirms() async throws {
        // The released versions showed no second sheet for it and left it without `seenAt`
        activities.insert(1, seenAt: 100, confirmed: false) { $0.doesExist = false }
        activities.insert(2, seenAt: nil, confirmed: false) {
            $0.isBoosted = true
            $0.boostTxIds = [Self.txid(1)]
        }
        wallet.addEvents([Self.received(2, history: true, extraOutputs: [Self.address(1)])])
        try await drain()
        wallet.addEvents([Self.confirmed(2)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertNotNil(activities.activity(2)?.seenAt)
    }

    func testAReplacementToAnotherAddressIsAnnouncedUnlessTheOldOneIsUnknown() async throws {
        wallet.addEvents([Self.received(1)])
        try await drain()
        wallet.addEvents([Self.received(2), Self.replaced(1, by: [2])])
        try await drain()
        XCTAssertEqual(activities.notices, [received(1), .receivedReplaced(txid: Self.txid(1)), received(2)])

        for unknown in ["", "Loading..."] {
            try setUpWithError()
            activities.insert(1, seenAt: 5, confirmed: false) { $0.address = unknown }
            wallet.addEvents([Self.received(2), Self.replaced(1, by: [2])])
            try await drain()
            XCTAssertEqual(activities.notices, [.receivedReplaced(txid: Self.txid(1))], unknown)
            XCTAssertNotNil(activities.activity(2)?.seenAt)
        }
    }

    func testAReplacementOfAnotherValueIsAnnounced() async throws {
        wallet.addEvents([Self.received(1, 50000)])
        try await drain()
        wallet.addEvents([Self.received(2, 60000), Self.replaced(1, by: [2])])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1), .receivedReplaced(txid: Self.txid(1)), received(2, sats: 60000)], "the sheet last")
    }

    func testAReplacementOfAPaymentThatWasNeverAnnouncedIsAnnounced() async throws {
        wallet.addEvents([Self.received(1, history: true)])
        try await drain()
        wallet.addEvents([Self.received(2, extraOutputs: [Self.address(1)]), Self.replaced(1, by: [2])])

        try await drain()

        XCTAssertEqual(activities.notices, [.receivedReplaced(txid: Self.txid(1)), received(2)])
    }

    func testAnOwnFeeBumpGivesNoNotice() async throws {
        wallet.addEvents([Self.received(1, -3000, own: true)])
        try await drain()
        wallet.addEvents([Self.received(2, -3500, own: true), Self.replaced(1, by: [2], own: true)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertEqual(activities.activity(1)?.doesExist, false)
    }

    func testAPaymentReplacedByAnotherDeviceIsTold() async throws {
        wallet.addEvents([Self.received(1, -3000, own: true)])
        try await drain()
        wallet.addEvents([Self.received(2, -3500), Self.replaced(1, by: [2])])

        try await drain()

        XCTAssertEqual(activities.notices, [.sentReplaced(txid: Self.txid(1))])
    }

    func testADroppedTransactionIsToldUnlessTheAppDismissedIt() async throws {
        wallet.addEvents([Self.received(1), Self.received(2, -3000, own: true)])
        try await drain()
        wallet.addEvents([Self.evicted(1), Self.evicted(2, own: true)])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1), .removed(txid: Self.txid(1))])
        XCTAssertEqual(activities.activity(1)?.doesExist, false)
        XCTAssertEqual(activities.activity(2)?.doesExist, false)
    }

    func testADroppedPaymentThatComesBackIsNotAnnouncedTwice() async throws {
        wallet.addEvents([Self.received(1)])
        try await drain()
        wallet.addEvents([Self.evicted(1)])
        try await drain()
        wallet.addEvents([Self.received(1), Self.confirmed(1)])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1), .removed(txid: Self.txid(1))])
        XCTAssertEqual(activities.activity(1)?.doesExist, true)
    }

    func testADropThatIsOverInTheSameReadGivesNoNotice() async throws {
        wallet.addEvents([Self.received(1)])
        try await drain()
        // Two syncs between two drains
        wallet.addEvents([Self.evicted(1), Self.received(1)])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1)])
        XCTAssertEqual(activities.activity(1)?.doesExist, true)
    }

    func testAReorganisedPaymentIsToldAndNotAnnouncedAgainWhenItConfirmsAgain() async throws {
        wallet.addEvents([Self.received(1), Self.confirmed(1)])
        try await drain()
        wallet.addEvents([Self.reorged(1)])
        try await drain()
        XCTAssertEqual(activities.activity(1)?.confirmed, false)
        wallet.addEvents([Self.confirmed(1)])

        try await drain()

        XCTAssertEqual(activities.notices, [received(1), .unconfirmed(txid: Self.txid(1))])
        XCTAssertEqual(activities.activity(1)?.confirmed, true)
    }

    func testAReorganisationThatIsOverInTheSameReadGivesNoNotice() async throws {
        wallet.addEvents([Self.confirmed(1, history: true)])
        try await drain()
        wallet.addEvents([Self.reorged(1), Self.confirmed(1, blockTime: Self.oldBlock)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAPaymentThatWasSilentInItsFirstBlockIsSilentInItsSecond() async throws {
        // One found by a full scan, one first seen in a block too old
        wallet.addEvents([Self.confirmed(1, history: true), Self.confirmed(2, blockTime: Self.oldBlock)])
        try await drain()
        wallet.addEvents([Self.reorged(1), Self.reorged(2)])
        try await drain()
        wallet.addEvents([Self.confirmed(1), Self.confirmed(2)])

        try await drain()

        XCTAssertEqual(activities.notices, [.unconfirmed(txid: Self.txid(1)), .unconfirmed(txid: Self.txid(2))])
    }

    func testAnEventWithoutAnActivityGivesNoNotice() async throws {
        wallet.addEvents([Self.evicted(1), Self.replaced(2, by: [3]), Self.reorged(4)])

        let result = try await drain()

        XCTAssertEqual(result.applied, 3)
        XCTAssertTrue(activities.notices.isEmpty)
    }

    // MARK: - Transfers and channels

    func testAWithdrawalFromSpendingIsMarkedATransferAndNotAnnounced() async throws {
        activities.sparkWithdrawals = [Self.txid(1)]
        wallet.addEvents([Self.received(1), Self.received(2)])

        try await drain()

        XCTAssertEqual(activities.activity(1)?.isTransfer, true)
        XCTAssertNil(activities.activity(1)?.channelId)
        XCTAssertEqual(activities.activity(2)?.isTransfer, false)
        XCTAssertEqual(activities.notices, [received(2)])
    }

    func testATransactionThatSpendsAClosedChannelsFundingIsMarkedWithTheChannelAndNotAnnounced() async throws {
        activities.closedChannels = [OnchainOutpoint(txid: Self.txid(900), vout: 1): "channel-a"]
        let closing = TxInput(txid: Self.txid(900), vout: 1, scriptsig: "", witness: [], sequence: 0)
        let other = TxInput(txid: Self.txid(900), vout: 0, scriptsig: "", witness: [], sequence: 0)
        wallet.addEvents([
            Self.received(1, inputs: [other, closing]),
            Self.received(2, inputs: [other]),
            Self.received(3, -900, own: true, inputs: [closing]),
        ])

        try await drain()

        XCTAssertEqual(activities.activity(1)?.isTransfer, true)
        XCTAssertEqual(activities.activity(1)?.channelId, "channel-a")
        XCTAssertEqual(activities.activity(2)?.isTransfer, false)
        XCTAssertEqual(activities.activity(3)?.isTransfer, false)
        XCTAssertEqual(activities.notices, [received(2)])
        XCTAssertEqual(activities.closedChannelReads, 1)
    }

    /// The wallet can find a cooperative close before the node has told it, and then it has no record.
    func testAChannelTheNodeStillListsCountsAsAClosedOneDoes() {
        let (first, second) = (OnchainOutpoint(txid: Self.txid(900), vout: 1), OnchainOutpoint(txid: Self.txid(901), vout: 0))
        XCTAssertEqual(
            OnchainEventPumpEnvironment.channelFundings(
                closed: [first: "closed"], known: [("listed", Self.txid(900), 1), ("open", Self.txid(901), 0)]
            ),
            [first: "closed", second: "open"]
        )
    }

    /// It spends the closing transaction, which is no funding output. The node need not run: the sweeps are on record.
    func testASweepOfAClosedChannelIsMarkedWithTheChannelAndNotAnnounced() async throws {
        activities.sweeps = [Self.txid(1): "channel-a", Self.txid(4): "channel-b"]
        let closing = TxInput(txid: Self.txid(901), vout: 0, scriptsig: "", witness: [], sequence: 0)
        wallet.addEvents([Self.received(1, inputs: [closing]), Self.received(2, inputs: [closing]), Self.confirmed(4)])

        try await drain()

        for (number, channel) in [(1, "channel-a"), (4, "channel-b")] {
            XCTAssertEqual(activities.activity(number)?.isTransfer, true)
            XCTAssertEqual(activities.activity(number)?.channelId, channel)
        }
        XCTAssertEqual(activities.activity(2)?.isTransfer, false)
        XCTAssertEqual(activities.notices, [received(2)])
        XCTAssertEqual(activities.sweepReads, 1)

        // It paid several channels, and another one is named first now
        activities.sweeps = [Self.txid(1): "channel-c"]
        wallet.addEvents([Self.confirmed(1)])
        try await drain()
        XCTAssertEqual(activities.activity(1)?.channelId, "channel-a")
    }

    func testAnActivityTheAppMarkedAsATransferKeepsItsMarkAndIsNotAnnounced() async throws {
        activities.insert(1, seenAt: nil, confirmed: false) {
            $0.isTransfer = true
            $0.channelId = "channel-b"
        }
        activities.sparkWithdrawals = [Self.txid(1)]
        wallet.addEvents([Self.received(1), Self.confirmed(1)])

        try await drain()

        XCTAssertEqual(activities.activity(1)?.channelId, "channel-b")
        XCTAssertTrue(activities.transferMarks.isEmpty)
        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAPaymentWhoseChangeIsAllTheWalletStillSeesStaysAPayment() async throws {
        // Sent from an address type that was turned off since: the event counts only the change
        activities.insert(1, seenAt: nil, confirmed: false) { $0.txType = .sent }
        activities.contacts[Self.address(1)] = "pubkyone"
        activities.sparkWithdrawals = [Self.txid(1)]
        wallet.addEvents([Self.received(1, 700), Self.confirmed(1, 700)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertTrue(activities.markedSeen.isEmpty)
        XCTAssertTrue(activities.transferMarks.isEmpty)
        XCTAssertTrue(activities.contactLookups.isEmpty)
        XCTAssertEqual(activities.activity(1)?.txType, .sent)
    }

    func testAnActivityOfAChannelIsNotAnnounced() async throws {
        activities.insert(1, seenAt: nil, confirmed: false) { $0.channelId = "channel-c" }
        wallet.addEvents([Self.confirmed(1)])

        try await drain()

        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testTheWithdrawalsAndClosedChannelsAreReadOncePerRead() async throws {
        let input = TxInput(txid: Self.txid(900), vout: 0, scriptsig: "", witness: [], sequence: 0)
        wallet.addEvents((1 ... 50).map { Self.received($0, history: true, inputs: [input]) })

        try await drain()

        XCTAssertEqual(activities.sparkReads, 1)
        XCTAssertEqual(activities.closedChannelReads, 1)
    }

    // MARK: - Activities the wallet does not list

    func testUnconfirmedActivitiesTheWalletDoesNotListAreHiddenAndNothingElse() async throws {
        await pump.setEffects(activities.effects)
        // What a released version left: only the first of these is a pending payment that is gone
        activities.insert(1, seenAt: 5, confirmed: false) { $0.contact = "pubkykept" }
        activities.insert(2, seenAt: nil, confirmed: false)
        activities.insert(3, seenAt: nil, confirmed: true)
        activities.insert(4, seenAt: nil, confirmed: false) { $0.doesExist = false }
        activities.insert(5, seenAt: nil, confirmed: false) { $0.isTransfer = true }
        activities.insert(6, seenAt: nil, confirmed: false)
        activities.insert(7, seenAt: nil, confirmed: false) { $0.txType = .sent }
        activities.insert(8, seenAt: nil, confirmed: false) { $0.createdAt = UInt64(Self.now.timeIntervalSince1970) }
        activities.insert(9, seenAt: nil, confirmed: false) { $0.walletId = "trezor:abc" }
        activities.insert(10, seenAt: nil, confirmed: false) {
            $0.createdAt = nil
            $0.timestamp = UInt64(Self.now.timeIntervalSince1970) + 5
        }
        activities.insert(11, seenAt: nil, confirmed: false) { $0.txType = .sent }
        wallet.listedTxids = [Self.txid(2)]
        activities.sparkWithdrawals = [Self.txid(6)]
        activities.sparkDeposits = [Self.txid(7)]
        let before = activities.activity(1)

        let hidden = try await pump.hideUnlisted(wallet)

        XCTAssertEqual(hidden, [Self.txid(1), Self.txid(11)])
        XCTAssertEqual(activities.removed, hidden)
        XCTAssertEqual(activities.unlisted, hidden)
        var expected = before
        expected?.doesExist = false
        XCTAssertEqual(activities.activity(1), expected)
        for kept in [2, 5, 6, 7, 8, 9, 10] {
            XCTAssertEqual(activities.activity(kept)?.doesExist, true, "\(kept)")
        }
        XCTAssertTrue(activities.notices.isEmpty)

        // A second run finds nothing to do
        let again = try await pump.hideUnlisted(wallet)
        XCTAssertEqual(again, [])
    }

    func testAnActivityIsMatchedByItsTxidAndNotByItsId() async throws {
        // ldk-node's id is no txid, and React Native's entry for a boosted payment has the parent's txid as id
        activities.insert(1, seenAt: nil, confirmed: false) { $0.id = String(Self.txid(1).reversed()) }
        activities.insert(2, seenAt: nil, confirmed: false) { $0.id = Self.txid(50) }
        activities.insert(3, seenAt: nil, confirmed: false) { $0.id = Self.txid(51) }
        // The wallet lists the first payment, the child of the second, and the parent of the third but not its child
        wallet.listedTxids = [Self.txid(1), Self.txid(2), Self.txid(51)]

        let hidden = try await pump.hideUnlisted(wallet)

        XCTAssertEqual(hidden, [Self.txid(3)])
    }

    func testAHiddenActivityIsBackWhenItsTransactionIsListedAfterAll() async throws {
        activities.insert(1, seenAt: nil, confirmed: false)
        try await pump.hideUnlisted(wallet)
        XCTAssertEqual(activities.activity(1)?.doesExist, false)

        wallet.addEvents([Self.received(1)])
        try await drain()

        XCTAssertEqual(activities.activity(1)?.doesExist, true)
        XCTAssertEqual(activities.notices, [received(1)])
    }

    func testNoDrainRunsBetweenTheListAndTheWrites() async throws {
        // The list was read without the transaction, whose `Received` waits to be applied
        activities.insert(1, seenAt: 5, confirmed: false)
        wallet.addEvents([Self.received(1)])
        let hold = Hold()
        wallet.listTransactionsHold = hold

        let pump = try XCTUnwrap(pump)
        let wallet = try XCTUnwrap(wallet)
        let hiding = Task { try await pump.hideUnlisted(wallet) }
        await hold.waitUntilReached()
        let draining = Task { try await pump.drain(wallet, walletIndex: 0) }
        try await Task.sleep(nanoseconds: 100_000_000)
        hold.release()
        _ = try await hiding.value
        _ = try await draining.value

        // Hidden first, then listed by the event: in the other order it would stay hidden
        XCTAssertEqual(activities.activity(1)?.doesExist, true)
    }

    func testAListOrADatabaseThatFailsHidesNothing() async throws {
        activities.insert(1, seenAt: nil, confirmed: false)
        wallet.listTransactionsError = OnchainWalletError.Persistence(reason: "broken")
        do {
            try await pump.hideUnlisted(wallet)
            XCTFail("did not fail")
        } catch {}
        wallet.listTransactionsError = nil
        activities.isDatabaseDown = true
        do {
            try await pump.hideUnlisted(wallet)
            XCTFail("did not fail")
        } catch {}

        XCTAssertEqual(activities.activity(1)?.doesExist, true)
    }

    func testForgettingTheFailuresWaitsForADrainThatIsRunning() async throws {
        wallet.addEvents([Self.received(1)])
        activities.poison = [Self.txid(1)]
        let hold = Hold()
        wallet.listEventsHold = hold

        let pump = try XCTUnwrap(pump)
        let wallet = try XCTUnwrap(wallet)
        let draining = Task { try await pump.drain(wallet, walletIndex: 0) }
        await hold.waitUntilReached()
        let forgetting = Task { try await pump.forgetFailures(walletIndex: 0) }
        try await Task.sleep(nanoseconds: 100_000_000)
        hold.release()
        _ = try? await draining.value
        try await forgetting.value

        // The drain counted its failure first, and that count is gone
        XCTAssertEqual(activities.failures[0], OnchainEventFailures())
    }

    // MARK: - Contacts and the rest of the app

    func testTheContactOfAnAddressIsSetOnAnIncomingPaymentThatHasNone() async throws {
        activities.contacts[Self.address(1)] = "pubkyone"
        activities.contacts[Self.address(2)] = "pubkytwo"
        activities.contacts[Self.address(3)] = "pubkythree"
        activities.insert(2, seenAt: 9, confirmed: false) { $0.contact = "pubkykept" }
        wallet.addEvents([Self.received(1, history: true), Self.confirmed(2), Self.received(3, -2000, own: true)])

        try await drain()

        XCTAssertEqual(activities.activity(1)?.contact, "pubkyone")
        XCTAssertEqual(activities.activity(2)?.contact, "pubkykept")
        XCTAssertNil(activities.activity(3)?.contact)
        XCTAssertEqual(activities.contactLookups, [Self.txid(1)])
    }

    func testEveryListedTransactionReachesTheRestOfTheAppWithItsOutputAddresses() async throws {
        wallet.addEvents([
            Self.received(1, extraOutputs: ["bcrt1qother"]), Self.confirmed(2, -3000, own: true, history: true), Self.reorged(2), Self.evicted(1),
        ])

        try await drain()

        XCTAssertEqual(activities.listed.map(\.txid), [Self.txid(1), Self.txid(2)])
        XCTAssertEqual(activities.listed.map(\.isConfirmed), [false, true])
        XCTAssertEqual(activities.listed.map(\.isHistory), [false, true])
        XCTAssertEqual(activities.listed.first?.addresses, [Self.address(1), "bcrt1qother"])
        XCTAssertEqual(activities.unlisted, [Self.txid(2), Self.txid(1)])
    }

    func testWithoutEffectsTheEventsStillReachTheActivities() async throws {
        wallet.addEvents([Self.received(1)])

        // Not wired: the pump has no effects until the app sets them
        let result = try await pump.drain(wallet, walletIndex: 0)

        XCTAssertEqual(result.applied, 1)
        XCTAssertNotNil(activities.activity(1)?.seenAt)
        XCTAssertTrue(activities.notices.isEmpty)
    }

    // MARK: - The shown address

    private func show(_ number: Int) {
        activities.defaults.set(Self.address(number), forKey: "onchainAddress")
    }

    func testAPaymentAScanFindsIsAnnouncedOnlyToAShownAddress() async throws {
        show(1)
        activities.shown.setLastShown(Self.address(2))
        wallet.addEvents([1, 2, 3].map { Self.received($0, history: true) } + [Self.confirmed(4, history: true)])
        try await drain()
        XCTAssertEqual(activities.notices, [received(1), received(2)])
        XCTAssertNotNil(activities.activity(1)?.seenAt)
        XCTAssertNil(activities.activity(3)?.seenAt)
        // A block of it is no news
        wallet.addEvents([Self.confirmed(1)])
        try await drain()
        XCTAssertEqual(activities.notices.count, 2)
    }

    func testAnOldPaymentToTheShownAddressStaysSilent() async throws {
        show(1)
        wallet.addEvents([Self.confirmed(1, blockTime: Self.oldBlock, history: true)])
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAPaymentThatWasToldIsOnlyMarkedAndWhatGoesBeyondItIsAnnounced() async throws {
        show(1)
        XCTAssertEqual(activities.shown.tell(address: Self.address(1), sats: 50000, listed: []), 50000)
        wallet.addEvents([Self.received(1, history: true)])
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertNotNil(activities.activity(1)?.seenAt)
        // The next payment to it was not told
        wallet.addEvents([Self.received(2, 700, extraOutputs: [Self.address(1)])])
        try await drain()
        XCTAssertEqual(activities.notices, [received(2, sats: 700)])
    }

    func testOnlyWhatGoesBeyondTheToldAmountIsAnnounced() async throws {
        XCTAssertEqual(activities.shown.tell(address: Self.address(1), sats: 30000, listed: []), 30000)
        wallet.addEvents([Self.received(1, history: true)])
        try await drain()
        XCTAssertEqual(activities.notices, [received(1, sats: 20000)])
    }

    func testOnlyAPaymentToldInFullCountsAsSeenWhenItStaysSilent() async throws {
        XCTAssertEqual(activities.shown.tell(address: Self.address(1), sats: 30000, listed: []), 30000)
        wallet.addEvents([Self.received(1, own: true)])
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertNil(activities.activity(1)?.seenAt, "the user does not know the rest")

        XCTAssertEqual(activities.shown.tell(address: Self.address(2), sats: 90000, listed: []), 90000)
        wallet.addEvents([Self.received(2, own: true)])
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertNotNil(activities.activity(2)?.seenAt)
    }

    func testAnEventThatIsReadAgainAfterADeathIsNotAnnouncedAfterItWasTold() async throws {
        XCTAssertEqual(activities.shown.tell(address: Self.address(1), sats: 50000, listed: []), 50000)
        wallet.addEvents([Self.received(1, history: true)])
        // The part was taken off, then the app died before the payment was marked
        activities.markSeenError = FakeFailure()
        wallet.acknowledgeError = FakeFailure()
        await drainFails()
        XCTAssertNil(activities.activity(1)?.seenAt)
        activities.markSeenError = nil
        wallet.acknowledgeError = nil
        restart()
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
        XCTAssertNotNil(activities.activity(1)?.seenAt)
    }

    func testAPaymentThatStaysSilentTakesItsPartOfTheToldAmountToo() async throws {
        XCTAssertEqual(activities.shown.tell(address: Self.address(1), sats: 50000, listed: []), 50000)
        wallet.addEvents([Self.confirmed(1, blockTime: Self.oldBlock, history: true)])
        try await drain()
        wallet.addEvents([Self.received(2, extraOutputs: [Self.address(1)])])
        try await drain()
        XCTAssertEqual(activities.notices, [received(2)])
    }

    func testAPaymentIsToldOnTheScreenOrByItsEventAndNeverTwice() async throws {
        show(1)
        // The screen first
        let first = await pump.tellShown(address: Self.address(1), sats: 50000)
        XCTAssertEqual(first, 50000)
        let again = await pump.tellShown(address: Self.address(1), sats: 50000)
        XCTAssertEqual(again, 0)
        wallet.addEvents([Self.received(1, history: true)])
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
        let afterEvent = await pump.tellShown(address: Self.address(1), sats: 50000)
        XCTAssertEqual(afterEvent, 0)

        // The event first
        show(2)
        wallet.addEvents([Self.received(2)])
        try await drain()
        XCTAssertEqual(activities.notices, [received(2)])
        let announced = await pump.tellShown(address: Self.address(2), sats: 50000)
        XCTAssertEqual(announced, 0)
        // A second payment to the address is told in full, and leaves nothing to a third
        let second = await pump.tellShown(address: Self.address(2), sats: 57000)
        XCTAssertEqual(second, 7000)
        wallet.addEvents([Self.received(3, 7000, extraOutputs: [Self.address(2)])])
        try await drain()
        XCTAssertEqual(activities.notices, [received(2)])
        let empty = await pump.tellShown(address: Self.address(2), sats: 0)
        XCTAssertEqual(empty, 0)
    }

    func testAToldPaymentIsNotToldAgainOnceTheScreenHasAnotherAddress() async throws {
        show(1)
        let told = await pump.tellShown(address: Self.address(1), sats: 50000)
        XCTAssertEqual(told, 50000)
        show(2)
        restart()
        wallet.addEvents([Self.received(1, history: true)])
        try await drain()
        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAnEventAppliedWhileTheScreenIsToldWaitsForIt() async throws {
        show(1)
        let wallet = try XCTUnwrap(wallet)
        let pump = try XCTUnwrap(pump)
        wallet.addEvents([Self.received(1)])
        try await drain()
        XCTAssertEqual(activities.notices, [received(1)])

        wallet.addEvents([Self.received(2, 700, extraOutputs: [Self.address(1)])])
        var drained: Task<Void, Never>?
        activities.duringPaidTo = {
            drained = Task { @Sendable in _ = try? await pump.drain(wallet, walletIndex: 0) }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let told = await pump.tellShown(address: Self.address(1), sats: 50700)
        activities.duringPaidTo = nil
        XCTAssertEqual(told, 700)
        await drained?.value
        XCTAssertEqual(activities.notices, [received(1)], "told on the screen")
    }

    func testNothingIsToldWhileTheActivitiesCannotBeRead() async throws {
        show(1)
        activities.isDatabaseDown = true
        let told = await pump.tellShown(address: Self.address(1), sats: 50000)
        XCTAssertEqual(told, 0)
        activities.isDatabaseDown = false
        wallet.addEvents([Self.received(1)])
        try await drain()
        XCTAssertEqual(activities.notices, [received(1)])
    }

    func testAnAddressTheAppLeavesDuringTheDrainStillCountsInItsNextRead() async throws {
        show(1)
        let defaults = activities.defaults
        activities.onListed = { _ in defaults.set("", forKey: "onchainAddress") }
        wallet.addEvents([Self.received(1, history: true), Self.received(2, history: true, extraOutputs: [Self.address(1)])])
        wallet.eventsPerRead = 1
        try await drain()
        XCTAssertEqual(activities.notices, [received(1), received(2)])
    }

    // MARK: - Several payments in one read

    /// Each sheet replaces the one before it, so the last notice is the one that stays.
    func testPaymentsOfOneReadAreAnnouncedOldestFirstAndTheShownAddressLast() async throws {
        show(3)
        wallet.addEvents([
            Self.received(1), Self.confirmed(3, blockTime: Self.recentBlock - 60), Self.confirmed(2, blockTime: Self.recentBlock),
            Self.confirmed(4, blockTime: Self.recentBlock - 30), Self.received(5),
        ])
        try await drain()
        XCTAssertEqual(activities.notices, [received(4), received(2), received(1), received(5), received(3)])
    }

    func testTheOrderIsTheSameWhenTheEventsAreAppliedOneByOne() async throws {
        show(1)
        activities.failsBatchesLargerThanOne = true
        wallet.addEvents([Self.received(1), Self.received(2)])
        try await drain()
        XCTAssertEqual(activities.notices, [received(2), received(1)])
    }

    func testWhatWasAppliedBeforeAnEventThatFailsIsAnnounced() async throws {
        activities.poison = [Self.txid(2)]
        wallet.addEvents([Self.received(1), Self.received(2)])
        await drainFails()
        XCTAssertEqual(activities.notices, [received(1)])
        activities.poison = []
        try await drain()
        XCTAssertEqual(activities.notices, [received(1), received(2)])
    }

    func testAPaymentStoredAsAnnouncedIsToldOnceWhenTheAcknowledgementFails() async throws {
        wallet.addEvents([Self.received(1)])
        wallet.acknowledgeError = OnchainWalletError.Persistence(reason: "disk")
        await drainFails()
        XCTAssertEqual(activities.notices, [received(1)])
        wallet.acknowledgeError = nil
        try await drain()
        XCTAssertEqual(activities.notices, [received(1)])
    }

    func testAWalletThatIsClosedBetweenTwoReadsIsNotReadAgain() async throws {
        wallet.eventsPerRead = 1
        wallet.addEvents([Self.received(1), Self.received(2)])
        await pump.setEffects(activities.effects)
        let wallet = try XCTUnwrap(wallet)

        let result = try await pump.drain(wallet, walletIndex: 0) { wallet.pendingEvents.count == 2 }

        XCTAssertEqual(result.applied, 1)
        XCTAssertEqual(activities.notices, [received(1)])
        XCTAssertNil(activities.activity(2))
    }

    // MARK: - After a restore

    func testAPaymentInABlockUpToTheRestoreIsListedAndNotAnnounced() async throws {
        show(3)
        wallet.addEvents([Self.confirmed(1, height: 99), Self.confirmed(2, height: 100), Self.confirmed(3, height: 100, history: true)])
        try await drain(historyHeight: 100)
        XCTAssertEqual(activities.notices, [])
        XCTAssertEqual(activities.count, 3)
        for number in 1 ... 3 {
            XCTAssertNotNil(activities.activity(number)?.seenAt, "\(number)")
        }

        wallet.addEvents([Self.confirmed(4, height: 101), Self.received(5), Self.received(6, history: true, extraOutputs: [Self.address(3)])])
        try await drain(historyHeight: 100)
        XCTAssertEqual(activities.notices, [received(4), received(5), received(6)])
    }

    func testWhileTheLookOfTheRestoreIsOwedAnUnconfirmedPaymentIsQuietAndSeen() async throws {
        for isOneRead in [false, true] {
            for isOneByOne in [false, true] {
                try setUpWithError()
                activities.failsBatchesLargerThanOne = isOneByOne
                wallet.addEvents([Self.received(1), Self.received(2, -3000, own: true)])
                if !isOneRead {
                    try await drain(historyHeight: 100, owesRestoreLook: true)
                    XCTAssertNotNil(activities.activity(1)?.seenAt)
                    XCTAssertEqual(activities.count, 2)
                }
                wallet.addEvents([Self.confirmed(1, height: 101)])
                try await drain(historyHeight: 100, owesRestoreLook: true)
                XCTAssertEqual(activities.notices, [], "one read: \(isOneRead), one by one: \(isOneByOne)")
                XCTAssertNil(activities.activity(2)?.seenAt)
            }
        }
    }

    func testWhileTheLookOfTheRestoreIsOwedAPaymentToAnAddressTheUserWasShownIsAnnouncedOnce() async throws {
        show(1)
        activities.shown.setLastShown(Self.address(2))
        XCTAssertEqual(activities.shown.tell(address: Self.address(3), sats: 30000, listed: []), 30000)
        wallet.addEvents([1, 2, 3, 4].map { Self.received($0) })
        try await drain(historyHeight: 100, owesRestoreLook: true)
        XCTAssertEqual(activities.notices, [received(1), received(2), received(3, sats: 20000)])
        wallet.addEvents([1, 2, 3, 4].map { Self.confirmed($0, height: 101) })
        try await drain(historyHeight: 100)
        XCTAssertEqual(activities.notices.count, 3)
    }

    /// It left the list before it was announced, so the user does not know of it.
    func testAPaymentToTheShownAddressThatWasDroppedBeforeItsNoticeIsAnnouncedWhenItComesBack() async throws {
        for isFoundByScan in [false, true] {
            for isInBlock in [false, true] {
                try setUpWithError()
                show(1)
                wallet.addEvents([Self.received(1, history: isFoundByScan), Self.evicted(1)])
                try await drain(historyHeight: 100, owesRestoreLook: true)
                XCTAssertEqual(activities.notices, [.removed(txid: Self.txid(1))])
                XCTAssertNil(activities.activity(1)?.seenAt)
                wallet.addEvents([isInBlock ? Self.confirmed(1, height: 101) : Self.received(1)])
                try await drain(historyHeight: 100, owesRestoreLook: true)
                XCTAssertEqual(
                    activities.notices, [.removed(txid: Self.txid(1)), received(1)], "by scan: \(isFoundByScan), in a block: \(isInBlock)"
                )
            }
        }
    }

    func testAReplacementOfAQuietPaymentIsAnnouncedWhenItPaysTheShownAddress() async throws {
        for isOneRead in [false, true] {
            try setUpWithError()
            show(2)
            wallet.addEvents([Self.received(1)])
            if !isOneRead {
                try await drain(historyHeight: 100, owesRestoreLook: true)
                XCTAssertNotNil(activities.activity(1)?.seenAt)
            }
            wallet.addEvents([Self.received(2), Self.replaced(1, by: [2])])
            try await drain(historyHeight: 100, owesRestoreLook: true)
            XCTAssertEqual(activities.notices, [.receivedReplaced(txid: Self.txid(1)), received(2)], "one read: \(isOneRead)")
        }
    }

    /// What is in a block follows the height alone.
    func testTheOwedLookChangesNothingForAConfirmedPayment() async throws {
        wallet.addEvents([Self.confirmed(1, height: 100), Self.confirmed(2, height: 101)])
        try await drain(historyHeight: 100, owesRestoreLook: true)
        XCTAssertEqual(activities.notices, [received(2)])
    }

    func testAPaymentThatWasQuietDuringTheLookStaysQuietAfterADeathBeforeTheAcknowledgement() async throws {
        wallet.addEvents([Self.received(1)])
        wallet.acknowledgeError = FakeFailure()
        do {
            try await drain(historyHeight: 100, owesRestoreLook: true)
            XCTFail("the drain did not fail")
        } catch {}
        wallet.acknowledgeError = nil
        restart()
        // The look has ended meanwhile
        try await drain(historyHeight: 100)
        XCTAssertEqual(activities.notices, [])
    }

    func testInARestoredWalletAPaymentAScanFoundUnconfirmedStaysSilentInItsBlock() async throws {
        for isOneRead in [false, true] {
            for isOneByOne in [false, true] {
                try setUpWithError()
                activities.failsBatchesLargerThanOne = isOneByOne
                wallet.addEvents([Self.received(1, history: true)])
                if !isOneRead {
                    try await drain(historyHeight: 99)
                    XCTAssertNotNil(activities.activity(1)?.seenAt)
                }
                wallet.addEvents([Self.confirmed(1, blockTime: Self.recentBlock)])
                try await drain(historyHeight: 99)
                XCTAssertEqual(activities.notices, [], "one read: \(isOneRead), one by one: \(isOneByOne)")
                XCTAssertNotNil(activities.activity(1)?.seenAt)
            }
        }
    }

    func testInARestoredWalletAReplacementOfAPaymentThatCountsAsHistoryIsNotAnnounced() async throws {
        for isOneRead in [false, true] {
            try setUpWithError()
            wallet.addEvents([Self.received(1, history: true)])
            if !isOneRead {
                try await drain(historyHeight: 99)
            }
            wallet.addEvents([Self.received(2, extraOutputs: [Self.address(1)]), Self.replaced(1, by: [2])])

            try await drain(historyHeight: 99)

            XCTAssertEqual(activities.notices, [.receivedReplaced(txid: Self.txid(1))], "one read: \(isOneRead)")
            XCTAssertNotNil(activities.activity(2)?.seenAt)
        }
    }

    func testInARestoredWalletWhatAScanFoundIsMarkedInOneWrite() async throws {
        wallet.addEvents((1 ... 300).map { $0 % 3 == 0 ? Self.received($0, history: true) : Self.confirmed($0, history: true) })
        try await drain(historyHeight: 100)
        XCTAssertEqual(activities.notices, [])
        XCTAssertEqual(activities.markedSeen.count, 300)
        XCTAssertEqual(activities.markSeenCalls, 1)
    }

    // MARK: - The rule

    func testTheAnnouncementRuleRowByRow() {
        typealias Receive = OnchainEventRules.Receive
        typealias Facts = OnchainEventRules.ActivityFacts
        let unseen = Facts()
        func row(
            _ amount: Int64 = 1000, own: Bool = false, history: Bool = false, block: UInt64? = nil, activity: Facts? = unseen,
            replaces: Bool = false, shown: Bool = false, told: UInt64 = 0,
            beforeRestore: Bool = false, look: Bool = false
        ) -> Receive {
            Receive(
                amountSats: amount, own: own, history: history, blockTime: block, activity: activity, replacesAnnounced: replaces,
                paysShownAddress: shown, isBeforeRestoreEnded: beforeRestore, isInRestoreLook: look, alreadyTold: told
            )
        }
        let rows: [(String, Receive, Bool)] = [
            ("unconfirmed, from somebody else", row(), true),
            ("unconfirmed, one satoshi", row(1), true),
            ("unconfirmed, nothing", row(0), false),
            ("unconfirmed, a payment", row(-1000), false),
            ("unconfirmed, own", row(own: true), false),
            ("unconfirmed, found by a full scan", row(history: true), false),
            ("unconfirmed, own and found by a full scan", row(own: true, history: true), false),
            ("confirmed, new block", row(block: Self.recentBlock), true),
            ("confirmed, old block", row(block: Self.oldBlock), false),
            ("confirmed, found by a full scan, new block", row(history: true, block: Self.recentBlock), false),
            ("confirmed, own change", row(own: true, block: Self.recentBlock), false),
            ("confirmed, a payment", row(-1000, block: Self.recentBlock), false),
            ("a transfer", row(activity: Facts(isTransfer: true)), false),
            ("of a channel", row(activity: Facts(hasChannel: true)), false),
            ("left the list", row(activity: Facts(doesExist: false)), false),
            ("no activity", row(activity: nil), false),
            ("replaces an announced payment of the same value", row(replaces: true), false),
            ("found by a full scan, to the shown address", row(history: true, shown: true), true),
            ("found by a full scan in a new block, to the shown address", row(history: true, block: Self.recentBlock, shown: true), true),
            ("found by a full scan in an old block, to the shown address", row(history: true, block: Self.oldBlock, shown: true), false),
            ("told already", row(shown: true, told: 1000), false),
            ("more than was told", row(history: true, shown: true, told: 999), true),
            ("during the look of the restore", row(look: true), false),
            ("during the look of the restore, to the shown address", row(shown: true, look: true), true),
            ("before the restore ended, new block", row(block: Self.recentBlock, beforeRestore: true), false),
            ("before the restore ended, to the shown address", row(block: Self.recentBlock, shown: true, beforeRestore: true), false),
        ]
        for (name, receive, expected) in rows {
            XCTAssertEqual(OnchainEventRules.announces(receive, now: Self.now), expected, name)
        }
    }

    func testTheAnnouncementRuleOverEveryCombination() {
        let activities: [OnchainEventRules.ActivityFacts?] = [
            nil, .init(), .init(isTransfer: true), .init(hasChannel: true), .init(doesExist: false),
        ]
        var announced = 0
        let inputs = [false, true].flatMap { replaces in
            [false, true].flatMap { shown in
                [false, true].flatMap { look in [UInt64(0), 546, .max].map { (replaces, shown, look, $0) } }
            }
        }
        let amounts: [Int64] = [.min, -546, -1, 0, 1, 546, 21_000_000 * 100_000_000]
        for amount in amounts {
            for own in [false, true] {
                for history in [false, true] {
                    for block in [nil, Self.recentBlock, Self.oldBlock] {
                        for activity in activities {
                            for (replaces, shown, look, told) in inputs {
                                let receive = OnchainEventRules.Receive(
                                    amountSats: amount, own: own, history: history, blockTime: block, activity: activity,
                                    replacesAnnounced: replaces, paysShownAddress: shown, isInRestoreLook: look, alreadyTold: told
                                )
                                // Every reason for silence, each on its own line
                                var expected = true
                                if amount <= 0 {
                                    expected = false
                                }
                                if own {
                                    expected = false
                                }
                                if history || look, !shown {
                                    expected = false
                                }
                                if amount > 0, UInt64(amount) <= told {
                                    expected = false
                                }
                                if activity != OnchainEventRules.ActivityFacts() {
                                    expected = false
                                }
                                if replaces {
                                    expected = false
                                }
                                if block == Self.oldBlock {
                                    expected = false
                                }
                                XCTAssertEqual(OnchainEventRules.announces(receive, now: Self.now), expected, "\(receive)")
                                announced += expected ? 1 : 0
                            }
                        }
                    }
                }
            }
        }
        // Unconfirmed or in a new block; 4 ways to the shown address and 1 that is neither history nor in the look; 3 amounts
        // of which nothing was told and 1 above what was
        XCTAssertEqual(announced, 2 * (4 + 1) * (3 + 1))
    }

    func testTheFailureRecordIsAFileThatAMissingOrBrokenOneReadsAsEmpty() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-events-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("events").appendingPathComponent("failures.json")
        XCTAssertEqual(OnchainEventFailureFile.load(url), OnchainEventFailures())

        var failures = OnchainEventFailures()
        failures.failing = .init(id: 7, txid: Self.txid(7), attempts: 2)
        failures.skipped = [.init(id: 3, txid: Self.txid(3), kind: "evicted", at: 10, error: "broken")]
        _ = OnchainEventFailureFile.save(failures, to: url)
        XCTAssertEqual(OnchainEventFailureFile.load(url), failures)

        try Data("not json".utf8).write(to: url)
        XCTAssertEqual(OnchainEventFailureFile.load(url), OnchainEventFailures())

        _ = OnchainEventFailureFile.save(failures, to: url)
        _ = OnchainEventFailureFile.save(OnchainEventFailures(), to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}

/// The pump as `OnchainWalletService` runs it: after an open, a sync and a full scan, and never for a wallet that is
/// not the open one.
final class OnchainEventPumpServiceTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var activities: FakeActivityStore!
    private var service: OnchainWalletService!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-events-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        let log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        try settings.markCreated()
        activities = FakeActivityStore(now: Date(timeIntervalSince1970: 1_800_000_000))
        service = OnchainWalletService(
            core: core.seam, environment: settings.seam,
            floorStore: OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") }),
            createdMark: settings.createdMark,
            pump: OnchainEventPump(environment: activities.environment)
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private typealias Events = OnchainEventPumpTests

    func testAnOpenAppliesWhatTheLastSessionLeftWithoutASync() async throws {
        let wallet = core.willOpen()
        wallet.addEvents([Events.received(1), Events.confirmed(1)])
        await service.setEventEffects(activities.effects)

        _ = try await service.open(walletIndex: 0)

        XCTAssertFalse(wallet.calls.contains("sync"))
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
        XCTAssertEqual(activities.activity(1)?.confirmed, true)
        XCTAssertEqual(activities.notices, [.received(txid: Events.txid(1), sats: 50000)])
    }

    /// The node is asked before the network is, so that its answer is there when the events are applied. Applying them asks
    /// nothing.
    func testASyncAndAScanAskTheNodeForSweepsBeforeTheyRun() async throws {
        let wallet = core.willOpen()
        try settings.forgetCreation()
        _ = try await service.open(walletIndex: 0)
        activities.onRefreshSweeps = { wallet.calls.filter { $0 == "sync" || $0.hasPrefix("fullScan") } }
        wallet.syncEvents = [Events.received(1)]

        try await service.syncAndScan()

        XCTAssertEqual(activities.callsAtSweepRefresh.map(\.count), [0, 1], "\(wallet.calls)")
        XCTAssertNotNil(activities.activity(1))
    }

    func testASyncAppliesWhatItFound() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncEvents = [Events.received(1)]

        try await service.syncAndScan()

        XCTAssertNotNil(activities.activity(1))
        XCTAssertEqual(wallet.eventCalls.suffix(3), ["list 1", "acknowledge 1", "list 0"])
    }

    func testASyncThatFailsStillAppliesWhatItStored() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncEvents = [Events.received(1)]
        wallet.syncError = OnchainWalletError.Connection(reason: "down")

        do {
            try await service.syncAndScan()
            XCTFail("the sync did not fail")
        } catch {}

        XCTAssertNotNil(activities.activity(1))
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
    }

    func testWhatASyncFoundShowsBeforeTheOwedScanEnds() async throws {
        settings.ldkIndexes = [OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: 3, unidentifiedIndex: nil)]
        let wallet = core.willOpen()
        try settings.forgetCreation()
        _ = try await service.open(walletIndex: 0)
        wallet.syncEvents = [Events.confirmed(1, history: true)]
        wallet.fullScanEvents = [Events.confirmed(2, history: true)]
        let hold = Hold()
        wallet.fullScanHold = hold

        let service = try XCTUnwrap(service)
        let syncing = Task { try await service.syncAndScan() }
        await hold.waitUntilReached()
        XCTAssertNotNil(activities.activity(1))
        XCTAssertNil(activities.activity(2))
        hold.release()
        try await syncing.value

        XCTAssertNotNil(activities.activity(2))
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
        XCTAssertTrue(activities.notices.isEmpty)
    }

    func testAFullScanAppliesWhatItFoundAlsoWhenItFails() async throws {
        try settings.forgetCreation()
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.scanSkips = [.init(addressType: .nativeSegwit, accountIndex: 0)]
        wallet.fullScanEvents = [Events.confirmed(1, history: true)]
        try await service.runOwedScan()
        XCTAssertNotNil(activities.activity(1))

        wallet.fullScanEvents = [Events.confirmed(2, history: true)]
        wallet.fullScanError = OnchainWalletError.Connection(reason: "down")
        do {
            try await service.runOwedScan()
            XCTFail("the scan did not fail")
        } catch {}
        XCTAssertNotNil(activities.activity(2))
    }

    func testAServerChangeAppliesWhatItsSyncFound() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncEvents = [Events.received(1)]

        try await service.setElectrumServer("ssl://other.example:50002")

        XCTAssertNotNil(activities.activity(1))
    }

    func testEventsThatCannotBeAppliedDoNotFailTheSyncAndAreTriedAgain() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncEvents = [Events.received(1)]
        activities.isDatabaseDown = true

        try await service.syncAndScan()
        XCTAssertEqual(wallet.pendingEvents.count, 1)
        do {
            try await service.drainEvents()
            XCTFail("the drain did not fail")
        } catch {}

        activities.isDatabaseDown = false
        try await service.syncAndScan()
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
        XCTAssertNotNil(activities.activity(1))
    }

    // MARK: - After a restore

    private func restore() async throws -> FakeOnchainWallet {
        activities.now = Date(timeIntervalSince1970: TimeInterval(Events.recentBlock))
        await service.setEventEffects(activities.effects)
        let wallet = core.willOpen()
        wallet.tipHeight = 100
        try await service.wipeForUsedSeed(walletIndex: 0)
        _ = try await service.open(walletIndex: 0)
        return wallet
    }

    /// Which look finds a payment from before the restore makes no difference.
    func testARestoredWalletAnnouncesNoPaymentFromBeforeItsFirstSync() async throws {
        let wallet = try await restore()
        wallet.syncEvents = [Events.confirmed(1, height: 90)]
        try await service.sync()
        XCTAssertEqual(try floorRecord().restoreTip, 100)

        wallet.tipHeight = 105
        wallet.syncEvents = [Events.confirmed(2, height: 100)]
        try await service.sync()
        wallet.fullScanEvents = [Events.confirmed(3, height: 95)]
        try await service.runOwedScan()
        XCTAssertEqual(try floorRecord().restoreTip, 100, "the first one stays")
        XCTAssertEqual(activities.notices, [])
        XCTAssertEqual(activities.count, 3)

        // The app starts again
        try await service.stop()
        let reopened = core.willOpen()
        reopened.tipHeight = 110
        _ = try await service.open(walletIndex: 0)
        reopened.syncEvents = [Events.confirmed(4, height: 100), Events.confirmed(5, height: 101), Events.received(6)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [.received(txid: Events.txid(5), sats: 50000), .received(txid: Events.txid(6), sats: 50000)])
        try await service.sync()
        XCTAssertEqual(activities.notices.count, 2)
    }

    func testUntilALookEndedEveryConfirmedPaymentIsFromBeforeTheRestore() async throws {
        let wallet = try await restore()
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        wallet.syncEvents = [Events.confirmed(1, height: 500), Events.received(2)]
        do {
            try await service.sync()
            XCTFail("the sync did not fail")
        } catch {}
        XCTAssertNil(try floorRecord().restoreTip)
        XCTAssertEqual(activities.notices, [])
        XCTAssertNotNil(activities.activity(2)?.seenAt)

        // The scan can be the first to end
        wallet.fullScanEvents = [Events.confirmed(3, height: 100), Events.confirmed(4, height: 101)]
        try await service.runOwedScan()
        XCTAssertEqual(try floorRecord().restoreTip, 100)
        XCTAssertEqual(activities.notices, [.received(txid: Events.txid(4), sats: 50000)])
    }

    private var nativeSegwit: OnchainAccount {
        OnchainAccount(addressType: .nativeSegwit, accountIndex: 0)
    }

    private var taproot: OnchainAccount {
        OnchainAccount(addressType: .taproot, accountIndex: 0)
    }

    private func notice(_ number: Int) -> OnchainEventNotice {
        .received(txid: Events.txid(number), sats: 50000)
    }

    func testAnUnconfirmedPaymentIsQuietUntilTheLookOfTheRestoreEnds() async throws {
        let wallet = try await restore()
        wallet.syncEvents = [Events.received(1)]
        try await service.sync()
        // The first look fails and is repeated
        wallet.fullScanEvents = [Events.received(2)]
        wallet.fullScanError = OnchainWalletError.Connection(reason: "")
        do {
            try await service.runOwedScan()
            XCTFail("the scan did not fail")
        } catch {}
        wallet.syncEvents = [Events.received(3)]
        try await service.sync()
        XCTAssertTrue(try floorRecord().owesRestoreLook(of: [nativeSegwit]))
        wallet.fullScanError = nil
        wallet.fullScanEvents = [Events.received(4, history: true)]
        try await service.runOwedScan()
        XCTAssertFalse(try floorRecord().owesRestoreLook(of: [nativeSegwit]))
        XCTAssertEqual(activities.notices, [])

        wallet.syncEvents = [Events.received(5)] + (1 ... 4).map { Events.confirmed($0, height: 101) }
        try await service.sync()
        XCTAssertEqual(activities.notices, [notice(5)])
        XCTAssertEqual(activities.count, 5)
    }

    func testAServerChangeDuringTheLookOfTheRestoreAnnouncesNoOldPayment() async throws {
        let wallet = try await restore()
        try await service.sync()
        let hold = Hold()
        wallet.fullScanHold = hold
        wallet.fullScanError = OnchainWalletError.SyncSuperseded
        let service = try XCTUnwrap(service)
        let scanning = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        wallet.syncEvents = [Events.received(1)]
        try await service.setElectrumServer("ssl://other.example:50002")
        settings.electrumUrl = "ssl://other.example:50002"
        hold.release()
        do {
            _ = try await scanning.value
            XCTFail("the scan did not fail")
        } catch {}
        XCTAssertNotNil(activities.activity(1)?.seenAt)
        XCTAssertTrue(try floorRecord().owesRestoreLook(of: [nativeSegwit]))

        wallet.fullScanHold = nil
        wallet.fullScanError = nil
        try await service.runOwedScan()
        wallet.syncEvents = [Events.confirmed(1, height: 101), Events.received(2)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [notice(2)])
    }

    func testAnAppKilledDuringTheLookOfTheRestoreIsStillInItAfterTheNextStart() async throws {
        let wallet = try await restore()
        try await service.sync()
        wallet.fullScanError = OnchainWalletError.WalletStopped
        _ = try? await service.runOwedScan()
        try await service.stop()

        let reopened = core.willOpen()
        // Stored by the wallet, and the app died before it applied it
        reopened.addEvents([Events.received(1)])
        _ = try await service.open(walletIndex: 0)
        reopened.syncEvents = [Events.received(2)]
        try await service.sync()
        XCTAssertEqual(activities.count, 2)
        XCTAssertEqual(activities.notices, [])
        try await service.runOwedScan()
        reopened.syncEvents = [Events.confirmed(1, height: 101), Events.confirmed(2, height: 101), Events.received(3)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [notice(3)])
    }

    func testALookOwedAfterTheOneOfTheRestoreSilencesNothing() async throws {
        // ldk-node never used Taproot, so the look at the types that are off leaves it out
        settings.ldkIndexes = [OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: 2, unidentifiedIndex: nil)]
        let wallet = try await restore()
        try await service.syncAndScan()
        XCTAssertTrue(try floorRecord().unlistedHidden)
        try await service.addMonitoredAddressType(.taproot)
        XCTAssertTrue(try floorRecord().isScanOwed(taproot))
        wallet.syncEvents = [Events.received(1)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [notice(1)])
    }

    /// The type comes with the settings of the backup, after the scan has begun.
    func testATypeLoadedDuringTheLookOfTheRestoreKeepsItOwed() async throws {
        // ldk-node never used Taproot, so the look at the types that are off leaves it out
        settings.ldkIndexes = [OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: 2, unidentifiedIndex: nil)]
        let wallet = try await restore()
        try await service.sync()
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)
        let scanning = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        try await service.addMonitoredAddressType(.taproot)
        hold.release()
        _ = try await scanning.value
        wallet.fullScanHold = nil
        let record = try floorRecord()
        XCTAssertFalse(record.isScanOwed(nativeSegwit))
        XCTAssertTrue(record.isScanOwed(taproot))
        wallet.syncEvents = [Events.received(1)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [])

        try await service.runOwedScan()
        wallet.syncEvents = [Events.received(2)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [notice(2)])
    }

    func testWhatTheLookFoundIsQuietAlsoWhenAnotherDrainReadsIt() async throws {
        try await assertTheLookIsQuiet(appDies: false)
    }

    func testWhatTheLookFoundIsQuietAlsoWhenTheAppDiesBeforeItIsRead() async throws {
        try await assertTheLookIsQuiet(appDies: true)
    }

    /// The scan is on record, and its own drain reads nothing.
    private func assertTheLookIsQuiet(appDies: Bool) async throws {
        var wallet = try await restore()
        try await service.sync()
        XCTAssertFalse(try floorRecord().scanEventsUnread, "no scan is on record")
        wallet.fullScanEvents = [Events.received(1)]
        wallet.listEventsError = OnchainWalletError.Persistence(reason: "died")
        try await service.runOwedScan()
        XCTAssertFalse(try floorRecord().isScanOwed(nativeSegwit))
        XCTAssertTrue(try floorRecord().scanEventsUnread)
        XCTAssertNil(activities.activity(1))

        if appDies {
            let left = wallet.pendingEvents
            try await service.stop()
            wallet = core.willOpen()
            wallet.tipHeight = 100
            wallet.addEvents(left)
            _ = try await service.open(walletIndex: 0)
        } else {
            wallet.listEventsError = nil
            _ = try await service.drainEvents()
        }
        XCTAssertNotNil(activities.activity(1))
        XCTAssertEqual(activities.notices, [])
        XCTAssertFalse(try floorRecord().scanEventsUnread)

        wallet.syncEvents = [Events.received(2)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [notice(2)], "what comes after the look is announced")
    }

    func testADrainThatReadTheEndBeforeTheScanKeepsTheLookOpen() async throws {
        let wallet = try await restore()
        try await service.sync()
        wallet.fullScanEvents = [Events.received(1)]
        let hold = Hold()
        wallet.listedNoEventsHold = hold
        let service = try XCTUnwrap(service)
        let drain = Task { try await service.drainEvents() }
        await hold.waitUntilReached()

        let scan = Task { try await service.runOwedScan() }
        for _ in 0 ..< 500 where try !floorRecord().scanEventsUnread {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try floorRecord().scanEventsUnread)
        hold.release()
        _ = try await drain.value
        _ = try await scan.value

        XCTAssertNotNil(activities.activity(1))
        XCTAssertEqual(activities.notices, [])
        XCTAssertFalse(try floorRecord().scanEventsUnread)
    }

    func testADrainThatFailsKeepsTheLookOpen() async throws {
        let wallet = try await restore()
        try await service.sync()
        wallet.fullScanEvents = [Events.received(1)]
        activities.isDatabaseDown = true
        try await service.runOwedScan()
        await service.drainEventsLogged()
        XCTAssertTrue(try floorRecord().scanEventsUnread)

        activities.isDatabaseDown = false
        try await service.sync()
        XCTAssertNotNil(activities.activity(1)?.seenAt)
        XCTAssertEqual(activities.notices, [])
        XCTAssertFalse(try floorRecord().scanEventsUnread)
    }

    func testAnEventOfTheLookThatCouldNotBeAppliedIsStillQuietAfterIt() async throws {
        let wallet = try await restore()
        wallet.syncEvents = [Events.received(1)]
        activities.isDatabaseDown = true
        try await service.sync()
        XCTAssertEqual(wallet.pendingEvents.count, 1)
        activities.isDatabaseDown = false
        try await service.runOwedScan()
        XCTAssertNotNil(activities.activity(1)?.seenAt)
        XCTAssertEqual(activities.notices, [])
    }

    func testWhichRecordsOweTheLookOfTheRestore() {
        let accounts = [nativeSegwit, taproot]
        var floors = OnchainWalletFloors(requiredGap: 1000)
        XCTAssertFalse(floors.owesRestoreLook(of: accounts), "not restored")
        floors.isRestored = true
        XCTAssertTrue(floors.owesRestoreLook(of: accounts))
        XCTAssertTrue(floors.scanned(stopGap: 20, accounts: accounts).owesRestoreLook(of: accounts), "the gap was too small")
        XCTAssertTrue(floors.scanned(stopGap: 1000, accounts: [nativeSegwit]).owesRestoreLook(of: accounts), "one of two")
        let whole = floors.scanned(stopGap: 1000, accounts: accounts)
        XCTAssertFalse(whole.owesRestoreLook(of: accounts), "also before the unlisted were hidden")
        XCTAssertFalse(whole.owesRestoreLook(of: accounts + [OnchainAccount(addressType: .nativeSegwit, accountIndex: 5)]), "watch-only")
        XCTAssertFalse(floors.withLostStore().owesRestoreLook(of: accounts), "no restore any more")
        floors.unlistedHidden = true
        XCTAssertFalse(floors.owesRestoreLook(of: accounts))
        floors.scanEventsUnread = true
        XCTAssertTrue(floors.owesRestoreLook(of: accounts), "what the scan found was not read")
        XCTAssertFalse(floors.withLostStore().scanEventsUnread)
    }

    /// The wallet is not complete before the scan ends, and a payment made meanwhile is seen first in its block.
    func testWithoutAnAnswerFromVssAPaymentBeforeTheScanEndsIsAnnouncedOnce() async throws {
        settings.ldkReadError = FakeFailure()
        let wallet = try await restore()
        try await service.sync()
        var facts = try await service.facts()
        XCTAssertFalse(facts.completeOnce)
        XCTAssertEqual(try floorRecord().restoreTip, 100)

        wallet.tipHeight = 101
        wallet.syncEvents = [Events.confirmed(1, height: 101)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [.received(txid: Events.txid(1), sats: 50000)])
        wallet.fullScanEvents = [Events.confirmed(2, height: 100), Events.confirmed(1, height: 101)]
        try await service.runOwedScan()
        try await service.sync()
        XCTAssertEqual(activities.notices.count, 1)
        XCTAssertEqual(try floorRecord().restoreTip, 100, "the first one stays")
        facts = try await service.facts()
        XCTAssertTrue(facts.importOwed)
    }

    /// A record an earlier build wrote after its first sync.
    func testARestoredWalletWithoutTheHeightGetsItFromItsNextSync() async throws {
        _ = try await restore()
        try await service.sync()
        try await service.stop()
        let url = try XCTUnwrap(directory).appendingPathComponent("wallet0/floors/floors.json")
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertNotNil(stored.removeValue(forKey: "restoreTip"))
        try JSONSerialization.data(withJSONObject: stored).write(to: url)

        let reopened = core.willOpen()
        reopened.tipHeight = 200
        _ = try await service.open(walletIndex: 0)
        let facts = try await service.facts()
        XCTAssertTrue(facts.completeOnce)
        XCTAssertTrue(facts.isRestored)
        reopened.syncEvents = [Events.confirmed(1, height: 200)]
        try await service.sync()
        XCTAssertEqual(try floorRecord().restoreTip, 200)
        XCTAssertEqual(activities.notices, [])
        reopened.syncEvents = [Events.confirmed(2, height: 201)]
        try await service.sync()
        XCTAssertEqual(activities.notices, [.received(txid: Events.txid(2), sats: 50000)])
    }

    func testAWalletThatWasNotRestoredAnnouncesAsBefore() async throws {
        activities.now = Date(timeIntervalSince1970: TimeInterval(Events.recentBlock))
        await service.setEventEffects(activities.effects)
        let wallet = core.willOpen()
        wallet.tipHeight = 100
        _ = try await service.open(walletIndex: 0)
        wallet.syncEvents = [Events.confirmed(1, height: 90), Events.received(2)]
        try await service.sync()
        XCTAssertNil(try floorRecord().restoreTip)
        XCTAssertEqual(Set(activities.notices.map { "\($0)" }), Set([notice(1), notice(2)].map { "\($0)" }))
    }

    // MARK: - Waits that end

    /// Nothing is deleted while others hold the events or the store, and the next try goes through.
    func testAWipeThatWaitsForTooLongDeletesNothing() async throws {
        for isRestore in [false, true] {
            try setUpWithError()
            _ = core.willOpen()
            _ = try await service.open(walletIndex: 0)
            _ = try await service.newAddress(account: nil)
            let before = try floorRecord()
            let hold = Hold()
            let service = try XCTUnwrap(service)
            func wipe(within limit: Duration?) async throws {
                if isRestore {
                    try await service.wipeForUsedSeed(walletIndex: 0, within: limit)
                } else {
                    try await service.wipe(walletIndex: 0, within: limit)
                }
            }
            func assertGivesUp(_ work: () async throws -> Void) async {
                do {
                    try await work()
                    XCTFail("did not give up")
                } catch {
                    XCTAssertTrue(error is OnchainTurnGate.TimedOut, "\(error)")
                }
            }

            let events = Task { try await service.whileNoEventIsApplied { await hold.wait() } }
            await hold.waitUntilReached()
            await assertGivesUp { try await wipe(within: .milliseconds(50)) }
            // This one keeps the store while it waits for the events
            let begun = expectation(description: "the second one runs")
            let store = Task {
                begun.fulfill()
                try await service.wipe(walletIndex: 0, within: .seconds(20))
            }
            await fulfillment(of: [begun], timeout: 5)
            try await Task.sleep(for: .milliseconds(100))
            await assertGivesUp { try await wipe(within: .milliseconds(50)) }
            await assertGivesUp { try await service.stop(within: .milliseconds(50)) }
            XCTAssertEqual(core.deletes, [])
            XCTAssertEqual(try floorRecord(), before)

            hold.release()
            try await events.value
            try await store.value
            XCTAssertEqual(core.deletes.count, 1)
            try await wipe(within: .seconds(20))
            XCTAssertEqual(core.deletes.count, 2)
        }
    }

    // MARK: - Activities the wallet does not list

    private func floorRecord() throws -> OnchainWalletFloors {
        let url = try XCTUnwrap(directory).appendingPathComponent("wallet0/floors/floors.json")
        return try JSONDecoder().decode(OnchainWalletFloors.self, from: Data(contentsOf: url))
    }

    /// A seed a released version used, opened for the first time: the import and the scan are owed.
    private func openUsedSeed() async throws -> FakeOnchainWallet {
        settings.ldkIndexes = [OnchainLdkRevealIndex(storageSuffix: "native_segwit", receiveIndex: 3, unidentifiedIndex: nil)]
        let wallet = core.willOpen()
        try settings.forgetCreation()
        _ = try await service.open(walletIndex: 0)
        // Left by the released version: one pending payment the wallet lists, one whose transaction is gone
        activities.insert(1, seenAt: 5, confirmed: false)
        activities.insert(2, seenAt: 5, confirmed: false)
        wallet.listedTxids = [Events.txid(1)]
        return wallet
    }

    func testTheFirstCompleteScanOfAUsedSeedHidesWhatTheWalletDoesNotListOnce() async throws {
        let wallet = try await openUsedSeed()

        try await service.syncAndScan()

        XCTAssertEqual(activities.activity(1)?.doesExist, true)
        XCTAssertEqual(activities.activity(2)?.doesExist, false)
        XCTAssertEqual(try floorRecord().unlistedHidden, true)

        // Once per store: from here core tells what leaves its list, and a payment it does not list yet stays
        activities.insert(3, seenAt: 5, confirmed: false)
        try await service.syncAndScan()
        XCTAssertEqual(activities.activity(3)?.doesExist, true)
        XCTAssertEqual(wallet.eventCalls.filter { $0 == "transactions" }.count, 1)

        // Also after the app was closed
        try await service.stop()
        let reopened = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try await service.syncAndScan()
        XCTAssertEqual(activities.activity(3)?.doesExist, true)
        XCTAssertFalse(reopened.eventCalls.contains("transactions"))
    }

    func testNothingIsHiddenWhileAWatchOnlyAccountIsNotLoaded() async throws {
        let account = settings.addAccount(index: 5)
        settings.accountsError = FakeFailure()
        let wallet = try await openUsedSeed()
        // The records cannot be read: whether an account is missing is not known
        try await service.syncAndScan()
        XCTAssertEqual(activities.activity(2)?.doesExist, true)

        // They can, and the account is not loaded
        settings.accountsError = nil
        try await service.syncAndScan()
        XCTAssertEqual(activities.activity(2)?.doesExist, true)
        XCTAssertEqual(try floorRecord().unlistedHidden, false)
        XCTAssertFalse(wallet.eventCalls.contains("transactions"))

        try await service.addAccount(OnchainAccount(addressType: .nativeSegwit, accountIndex: 5), xpub: account.xpub)
        try await service.importLdkIndexes()
        try await service.syncAndScan()
        XCTAssertEqual(activities.activity(2)?.doesExist, false)
    }

    /// The type is loaded for its look, so its payments are in the list.
    func testAPaymentThatIsGoneIsHiddenWhileAnAddressTypeThatWasUsedIsSwitchedOff() async throws {
        for isReserved in [false, true] {
            try setUpWithError()
            let wallet = try await openUsedSeed()
            if isReserved {
                // Known from another phone's reservations only
                settings.reservedIndexes = [.taproot: 0]
            } else {
                settings.ldkIndexes.append(OnchainLdkRevealIndex(storageSuffix: "taproot", receiveIndex: 2, unidentifiedIndex: nil))
            }
            wallet.addTypeErrors = ["taproot": OnchainWalletError.Persistence(reason: "broken")]
            for _ in 0 ... OnchainWalletService.maxTypeLoads {
                try await service.syncAndScan()
            }
            XCTAssertEqual(activities.activity(2)?.doesExist, true, "\(isReserved): the type did not load")
            XCTAssertEqual(try floorRecord().unlistedHidden, false)
            XCTAssertFalse(wallet.eventCalls.contains("transactions"))

            // Tried again at the next open
            try await service.stop()
            let reopened = core.willOpen()
            reopened.listedTxids = wallet.listedTxids
            _ = try await service.open(walletIndex: 0)
            try await service.syncAndScan()
            XCTAssertEqual(activities.activity(2)?.doesExist, false, "\(isReserved)")
            XCTAssertEqual(activities.activity(1)?.doesExist, true)
            XCTAssertEqual(try floorRecord().unlistedHidden, true)
            XCTAssertEqual(try floorRecord().offTypesLooked, false, "it runs before the look is decided")
        }
    }

    func testAReplacedOrMovedStoreStartsWithoutTheFailuresOfTheOldOne() async throws {
        for isMoved in [false, true] {
            try setUpWithError()
            let wallet = core.willOpen()
            _ = try await service.open(walletIndex: 0)
            wallet.addEvents([Events.received(1)])
            activities.poison = [Events.txid(1)]
            _ = try? await service.drainEvents()
            XCTAssertEqual(activities.failures[0]?.failing?.attempts, 1)
            try await service.stop()
            if isMoved {
                try await service.moveStoreAside(walletIndex: 0)
            } else {
                core.willFail(.StoreCorrupt(reason: "bad"))
                core.willOpen()
                _ = try await service.open(walletIndex: 0)
            }
            XCTAssertNil(activities.failures[0]?.failing, "\(isMoved)")
        }
    }

    func testAServerChangeThatFailsAppliesWhatItsSyncStored() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.syncEvents = [Events.received(1)]
        wallet.syncError = OnchainWalletError.Timeout
        do {
            try await service.setElectrumServer("ssl://other.example:50002")
            XCTFail("the change did not fail")
        } catch OnchainWalletError.Timeout {}
        XCTAssertNotNil(activities.activity(1))
        XCTAssertEqual(wallet.electrumUrl, settings.electrumUrl)
    }

    func testNothingIsHiddenWhileAScanIsOwedAndAnImportThatFailsHoldsNothingBack() async throws {
        let wallet = try await openUsedSeed()
        settings.ldkReadError = OnchainWalletError.Connection(reason: "down")
        wallet.fullScanError = OnchainWalletError.Connection(reason: "down")
        do {
            try await service.syncAndScan()
            XCTFail("the sync did not fail")
        } catch {}
        XCTAssertEqual(activities.activity(2)?.doesExist, true)

        XCTAssertEqual(try floorRecord().unlistedHidden, false)
        XCTAssertFalse(wallet.eventCalls.contains("transactions"))

        // The scan ran, the import has no answer and may never get one. It stays owed
        wallet.fullScanError = nil
        try await service.runOwedScan()
        XCTAssertTrue(try floorRecord().importOwed)
        XCTAssertEqual(activities.activity(2)?.doesExist, false)
        XCTAssertEqual(try floorRecord().unlistedHidden, true)
    }

    func testNothingIsHiddenWhileASyncIsOwed() async throws {
        let wallet = try await openUsedSeed()
        try await service.importLdkIndexes()
        let hold = Hold()
        wallet.fullScanHold = hold
        let service = try XCTUnwrap(service)
        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        // Another phone's reservation arrives: the scan counts, and does not ask for these addresses
        settings.reservedIndexes = [.nativeSegwit: 9]
        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("an address was handed out")
        } catch is OnchainWalletScanOwed {}
        hold.release()
        _ = try await scan.value
        XCTAssertEqual(activities.activity(2)?.doesExist, true)
        XCTAssertEqual(try floorRecord().unlistedHidden, false)

        try await service.sync()
        XCTAssertEqual(activities.activity(2)?.doesExist, false)
        XCTAssertEqual(try floorRecord().unlistedHidden, true)
    }

    func testAStepThatFailsLeavesTheScanDoneAndIsMadeUpForByALaterSync() async throws {
        let wallet = try await openUsedSeed()
        wallet.listTransactionsError = OnchainWalletError.Persistence(reason: "broken")

        try await service.syncAndScan()

        // The scan stands: addresses are handed out and no scan is owed
        XCTAssertEqual(activities.activity(2)?.doesExist, true)
        XCTAssertEqual(try floorRecord().unlistedHidden, false)
        let address = try await service.newAddress(account: nil)
        XCTAssertEqual(address.index, 4)
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }.count, 1)

        // Still failing: nothing else changes
        try await service.syncAndScan()
        _ = try await service.newAddress(account: nil)
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }.count, 1)
        XCTAssertEqual(try floorRecord().unlistedHidden, false)

        // Made up for by a sync, without another scan. A payment that came in meanwhile is listed and stays
        wallet.listTransactionsError = nil
        wallet.syncEvents = [Events.received(7)]
        wallet.listedTxids.append(Events.txid(7))
        try await service.syncAndScan()
        XCTAssertEqual(activities.activity(2)?.doesExist, false)
        XCTAssertEqual(activities.activity(1)?.doesExist, true)
        XCTAssertEqual(activities.activity(7)?.doesExist, true)
        XCTAssertEqual(try floorRecord().unlistedHidden, true)
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }.count, 1)
    }

    func testAnAppThatDiedBetweenTheScanAndTheStepMakesUpForItAtTheNextSync() async throws {
        let wallet = try await openUsedSeed()
        wallet.listTransactionsError = OnchainWalletError.Persistence(reason: "died")
        try await service.syncAndScan()
        try await service.stop()

        let reopened = core.willOpen()
        reopened.listedTxids = [Events.txid(1)]
        _ = try await service.open(walletIndex: 0)
        XCTAssertEqual(activities.activity(2)?.doesExist, true)
        try await service.syncAndScan()

        XCTAssertEqual(activities.activity(2)?.doesExist, false)
        XCTAssertEqual(activities.activity(1)?.doesExist, true)
        XCTAssertFalse(reopened.calls.contains { $0.hasPrefix("fullScan") })
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("fullScan") }.count, 1)
    }

    func testAWalletThatIsNewHidesNothing() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        activities.insert(1, seenAt: 5, confirmed: false)

        try await service.syncAndScan()

        XCTAssertEqual(activities.activity(1)?.doesExist, true)
        XCTAssertFalse(wallet.eventCalls.contains("transactions"))
    }

    func testAFailedSyncHidesNothing() async throws {
        let wallet = try await openUsedSeed()
        wallet.listTransactionsError = OnchainWalletError.Persistence(reason: "broken")
        try await service.syncAndScan()
        wallet.listTransactionsError = nil
        wallet.syncError = OnchainWalletError.Connection(reason: "down")

        do {
            try await service.syncAndScan()
            XCTFail("the sync did not fail")
        } catch {}

        XCTAssertEqual(activities.activity(2)?.doesExist, true)
    }

    func testTheMarkIsNotInAnOlderRecordAndALostStoreClearsIt() throws {
        let older = try JSONDecoder().decode(OnchainWalletFloors.self, from: Data(#"{"requiredGap":1000,"scanned":["nativeSegwit:0"]}"#.utf8))
        XCTAssertFalse(older.unlistedHidden)

        var done = older
        done.unlistedHidden = true
        let stored = try JSONDecoder().decode(OnchainWalletFloors.self, from: JSONEncoder().encode(done))
        XCTAssertTrue(stored.unlistedHidden)
        XCTAssertFalse(done.withLostStore().unlistedHidden)
        XCTAssertFalse(done.withLostRecord().unlistedHidden)
    }

    func testAWipeWhoseRecordCannotBeRemovedStillForgetsTheFailures() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.addEvents([Events.received(1)])
        activities.poison = [Events.txid(1)]
        do {
            try await service.drainEvents()
            XCTFail("the drain did not fail")
        } catch {}
        let folder = try XCTUnwrap(directory).appendingPathComponent("wallet0/floors")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        do {
            try await service.wipe(walletIndex: 0)
            XCTFail("the wipe did not fail")
        } catch {}

        XCTAssertEqual(activities.failures[0], OnchainEventFailures())
    }

    func testAScanIsRecordedBeforeItsEventsAreApplied() async throws {
        let wallet = try await openUsedSeed()
        try await service.importLdkIndexes()
        wallet.fullScanEvents = [Events.confirmed(9, history: true)]
        let hold = Hold()
        wallet.listEventsHold = hold

        let service = try XCTUnwrap(service)
        let scanning = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        // An app that dies here owes no second scan
        XCTAssertFalse(try floorRecord().scanned.isEmpty)
        XCTAssertNil(activities.activity(9))
        wallet.listEventsHold = nil
        hold.release()
        _ = try await scanning.value

        XCTAssertNotNil(activities.activity(9))
        // A full scan alone, without a sync after it, is followed by the step
        XCTAssertEqual(activities.activity(2)?.doesExist, false)
    }

    func testNothingIsHiddenWhileAnAccountThatWasLoadedDuringTheScanOwesItsOwn() async throws {
        let wallet = try await openUsedSeed()
        try await service.importLdkIndexes()
        let hold = Hold()
        wallet.fullScanHold = hold

        let service = try XCTUnwrap(service)
        let scanning = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        try await service.addMonitoredAddressType(.taproot)
        hold.release()
        _ = try await scanning.value

        XCTAssertEqual(activities.activity(2)?.doesExist, true)
        XCTAssertEqual(try floorRecord().unlistedHidden, false)
    }

    func testAnOpenThatIsCancelledDuringItsDrainReturnsWithTheWalletOpen() async throws {
        let wallet = core.willOpen()
        wallet.addEvents([Events.received(1)])
        let hold = Hold()
        wallet.listEventsHold = hold

        let service = try XCTUnwrap(service)
        let opening = Task { try await service.open(walletIndex: 0) }
        await hold.waitUntilReached()
        opening.cancel()
        wallet.listEventsHold = nil
        hold.release()
        _ = try await opening.value

        try await service.drainEvents()
        XCTAssertNotNil(activities.activity(1))
    }

    func testAWalletThatIsNotOpenHasNoEventsToApply() async throws {
        do {
            try await service.drainEvents()
            XCTFail("the drain did not fail")
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen, "\(error)")
        }
    }

    /// `wipe` and the hide step hold the store turn while they wait for the pump's, and an effect runs inside the
    /// pump's turn. So an effect cannot wait for the wallet: it is a plain function, and what needs the wallet runs
    /// in a task of its own.
    func testAnEffectThatNeedsTheWalletDuringAWipeHoldsNothingUp() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let service = try XCTUnwrap(service)
        let hold = Hold()
        wallet.acknowledgeHold = hold
        let asked = Hold()
        var effects = OnchainEventEffects()
        effects.listed = { _, _, _, _ in
            Task {
                _ = try? await service.newAddress(account: nil)
                await asked.wait()
            }
        }
        await service.setEventEffects(effects)
        wallet.addEvents([Events.received(1)])

        let draining = Task { try? await service.drainEvents() }
        await hold.waitUntilReached()
        let wiping = Task { try? await service.wipe(walletIndex: 0) }
        try await Task.sleep(nanoseconds: 100_000_000)
        hold.release()
        _ = await draining.value
        _ = await wiping.value
        await asked.waitUntilReached()
        asked.release()
    }

    /// The first read is told before the store is deleted, and no other read follows.
    func testAWipeBetweenTwoReadsTellsNothingAfterwards() async throws {
        let wallet = core.willOpen()
        wallet.eventsPerRead = 1
        await service.setEventEffects(activities.effects)
        _ = try await service.open(walletIndex: 0)
        let service = try XCTUnwrap(service)
        let hold = Hold()
        wallet.acknowledgeHold = hold
        wallet.addEvents([Events.received(1), Events.received(2)])

        let draining = Task { try? await service.drainEvents() }
        await hold.waitUntilReached()
        let begun = expectation(description: "the second one runs")
        let wiping = Task {
            begun.fulfill()
            try await service.wipe(walletIndex: 0)
        }
        await fulfillment(of: [begun], timeout: 5)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(core.deletes, [])
        hold.release()
        try await wiping.value
        _ = await draining.value

        XCTAssertEqual(activities.notices, [.received(txid: Events.txid(1), sats: 50000)])
        XCTAssertNil(activities.activity(2))
    }

    func testAWipeForgetsTheFailuresOfTheStoreItDeletes() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.addEvents([Events.received(1)])
        activities.poison = [Events.txid(1)]
        do {
            try await service.drainEvents()
            XCTFail("the drain did not fail")
        } catch {}
        XCTAssertEqual(activities.failures[0]?.failing?.attempts, 1)

        try await service.wipe(walletIndex: 0)

        XCTAssertEqual(activities.failures[0], OnchainEventFailures())
    }
}

struct FakeFailure: Error {}

/// A stand-in for the activity database and the rest of the app. `apply` follows bitkit-core's rules as far as the
/// pump reads them: an activity is found by its txid, made once, and keeps what the app stored on it.
final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

final class FakeActivityStore: @unchecked Sendable {
    private let lock = NSLock()
    var now: Date
    private var stored: [String: OnchainActivity] = [:]
    private var storedApplyCalls: [[UInt64]] = []
    private var storedCreatedIds: [[String]] = []
    private var storedWalletIds: Set<String> = []
    private var storedNotices: [OnchainEventNotice] = []
    private var storedListed: [(txid: String, isConfirmed: Bool, isHistory: Bool, addresses: [String])] = []
    private var storedUnlisted: [String] = []
    private var storedRemoved: [String] = []
    private var storedMarkSeenCalls = 0
    private var storedSparkReads = 0
    private var storedMarkedSeen: [String] = []
    private var storedContactLookups: [String] = []
    private var storedTransferMarks: [String] = []
    private var storedClosedChannelReads = 0
    private var storedSweepReads = 0
    private var storedFailures: [Int: OnchainEventFailures] = [:]

    /// Events of these transactions cannot be applied.
    var poison: Set<String> = []
    /// As a full disk: every write fails, and an apply that writes nothing succeeds: one without events, or with
    /// events that only change activities that are not there.
    var isDatabaseDown = false
    var failuresCannotBeSaved = false
    /// Seconds since `started` on the clock that only goes forward.
    var elapsed: TimeInterval = 0
    private let started = ContinuousClock.now
    /// The transactions whose details are stored.
    var details: Set<String> = []
    private var storedDetailWrites = 0
    var detailWrites: Int {
        lock.withLock { storedDetailWrites }
    }

    var failsBatchesLargerThanOne = false
    var markSeenError: Error?
    /// The contact each address was handed to.
    var contacts: [String: String] = [:]
    var closedChannels: [OnchainOutpoint: String] = [:]
    var sweeps: [String: String] = [:]
    var sparkWithdrawals: Set<String> = []
    var sparkDeposits: Set<String> = []
    /// Where the receive screen and the app keep the shown addresses.
    let defaults = MemoryDefaults()
    let shown: OnchainShownAddresses
    /// Runs when a transaction is listed, as the app's own receiver.
    var duringPaidTo: (() async -> Void)?
    var onListed: ((String) -> Void)?
    /// What the test reads when the node is asked for its sweeps, and what it read each time.
    var onRefreshSweeps: (() -> [String])?
    private(set) var callsAtSweepRefresh: [[String]] = []

    init(now: Date) {
        self.now = now
        shown = OnchainShownAddresses(defaults: defaults)
    }

    var applyCalls: [[UInt64]] {
        lock.withLock { storedApplyCalls.filter { !$0.isEmpty } }
    }

    var createdIds: [[String]] {
        lock.withLock { storedCreatedIds }
    }

    var walletIds: Set<String> {
        lock.withLock { storedWalletIds }
    }

    var notices: [OnchainEventNotice] {
        lock.withLock { storedNotices }
    }

    var listed: [(txid: String, isConfirmed: Bool, isHistory: Bool, addresses: [String])] {
        lock.withLock { storedListed }
    }

    var removed: [String] {
        lock.withLock { storedRemoved }
    }

    var markSeenCalls: Int {
        lock.withLock { storedMarkSeenCalls }
    }

    var sparkReads: Int {
        lock.withLock { storedSparkReads }
    }

    var unlisted: [String] {
        lock.withLock { storedUnlisted }
    }

    var markedSeen: [String] {
        lock.withLock { storedMarkedSeen }
    }

    var contactLookups: [String] {
        lock.withLock { storedContactLookups }
    }

    var transferMarks: [String] {
        lock.withLock { storedTransferMarks }
    }

    var sweepReads: Int {
        lock.withLock { storedSweepReads }
    }

    var closedChannelReads: Int {
        lock.withLock { storedClosedChannelReads }
    }

    var failures: [Int: OnchainEventFailures] {
        lock.withLock { storedFailures }
    }

    var count: Int {
        lock.withLock { stored.count }
    }

    func activity(_ number: Int) -> OnchainActivity? {
        lock.withLock { stored[OnchainEventPumpTests.txid(number)] }
    }

    func update(_ number: Int, _ change: (inout OnchainActivity) -> Void) {
        lock.withLock {
            if var activity = stored[OnchainEventPumpTests.txid(number)] {
                change(&activity)
                stored[activity.txId] = activity
            }
        }
    }

    /// An incoming payment as a released version stored it, with the id ldk-node gave it.
    func insert(_ number: Int, seenAt: UInt64?, confirmed: Bool, _ change: (inout OnchainActivity) -> Void = { _ in }) {
        let txid = OnchainEventPumpTests.txid(number)
        var activity = OnchainActivity(
            walletId: "bitkit", id: "ldk-\(number)", txType: .received, txId: txid, value: 50000, fee: 0, feeRate: 1,
            address: OnchainEventPumpTests.address(number), confirmed: confirmed, timestamp: 1000, isBoosted: false, boostTxIds: [],
            isTransfer: false, doesExist: true, confirmTimestamp: confirmed ? 1000 : nil, channelId: nil, transferTxId: nil,
            contact: nil, createdAt: 1000, updatedAt: 1000, seenAt: seenAt
        )
        change(&activity)
        lock.withLock { stored[txid] = activity }
    }

    /// Whether bitkit-core writes anything for the event. Called with the lock held.
    private func writes(_ event: OnchainWalletEvent) -> Bool {
        switch event.kind {
        case .received, .confirmed: true
        case .replaced, .reorged, .evicted: stored[event.txid] != nil
        }
    }

    func apply(_ events: [OnchainWalletEvent], walletId: String = "bitkit") throws {
        try lock.withLock {
            storedApplyCalls.append(events.map(\.id))
            storedWalletIds.insert(walletId)
            // One transaction: an event that fails leaves nothing of its batch behind
            if (isDatabaseDown && events.contains(where: writes)) || (failsBatchesLargerThanOne && events.count > 1) || events
                .contains(where: { poison.contains($0.txid) })
            {
                throw FakeFailure()
            }
            var created: [String] = []
            for event in events {
                switch event.kind {
                case .received, .confirmed: details.insert(event.txid)
                case .replaced, .reorged, .evicted: break
                }
                switch event.kind {
                case let .received(transaction):
                    if found(event.txid, transaction, confirmedAt: nil) {
                        created.append(event.txid)
                    }
                case let .confirmed(transaction, _, _, blockTime):
                    if found(event.txid, transaction, confirmedAt: blockTime) {
                        created.append(event.txid)
                    }
                case let .replaced(conflicts):
                    stored[event.txid]?.doesExist = false
                    stored[event.txid]?.isBoosted = false
                    for conflict in conflicts where stored[conflict]?.boostTxIds.contains(event.txid) == false {
                        stored[conflict]?.boostTxIds.append(event.txid)
                        stored[conflict]?.isBoosted = true
                    }
                case .reorged:
                    stored[event.txid]?.confirmed = false
                    stored[event.txid]?.confirmTimestamp = nil
                case .evicted:
                    stored[event.txid]?.doesExist = false
                }
            }
            if !events.isEmpty {
                storedCreatedIds.append(created)
            }
            _ = created
        }
    }

    private func found(_ txid: String, _ transaction: OnchainEventTransaction, confirmedAt: UInt64?) -> Bool {
        if var activity = stored[txid] {
            activity.confirmed = confirmedAt != nil
            activity.confirmTimestamp = confirmedAt
            activity.doesExist = true
            stored[txid] = activity
            return false
        }
        let sent = transaction.amountSats < 0
        stored[txid] = OnchainActivity(
            walletId: "bitkit", id: txid, txType: sent ? .sent : .received, txId: txid,
            value: transaction.amountSats.magnitude - (sent ? transaction.feeSats ?? 0 : 0), fee: transaction.feeSats ?? 0, feeRate: 1,
            address: transaction.address ?? "Loading...", confirmed: confirmedAt != nil, timestamp: transaction.firstSeen, isBoosted: false,
            boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: confirmedAt, channelId: nil, transferTxId: nil,
            contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
        )
        return true
    }

    var environment: OnchainEventPumpEnvironment {
        OnchainEventPumpEnvironment(
            walletId: { "bitkit" },
            apply: { try self.apply($1, walletId: $0) },
            writeDetails: { _, _ in
                try self.lock.withLock {
                    self.storedDetailWrites += 1
                    if self.isDatabaseDown {
                        throw FakeFailure()
                    }
                }
            },
            activity: { _, txid in self.lock.withLock { self.stored[txid] } },
            markSeen: { activities in
                try self.lock.withLock {
                    if let error = self.markSeenError {
                        throw error
                    }
                    if self.isDatabaseDown {
                        throw FakeFailure()
                    }
                    self.storedMarkSeenCalls += 1
                    for activity in activities {
                        self.stored[activity.txId]?.seenAt = UInt64(self.now.timeIntervalSince1970)
                        self.storedMarkedSeen.append(activity.txId)
                    }
                }
            },
            attributeContact: { _, txid, address, _ in
                self.lock.withLock {
                    self.storedContactLookups.append(txid)
                    if self.stored[txid]?.contact == nil {
                        self.stored[txid]?.contact = self.contacts[address]
                    }
                }
            },
            sweepChannels: {
                self.lock.withLock {
                    self.storedSweepReads += 1
                    return self.sweeps
                }
            },
            closedChannelFundings: {
                self.lock.withLock {
                    self.storedClosedChannelReads += 1
                    return self.closedChannels
                }
            },
            sparkWithdrawalTxids: {
                self.lock.withLock {
                    self.storedSparkReads += 1
                    return self.sparkWithdrawals
                }
            },
            sparkDepositTxids: { self.lock.withLock { self.sparkDeposits } },
            markTransfer: { txid, channelId in
                self.lock.withLock {
                    self.storedTransferMarks.append(txid)
                    self.stored[txid]?.isTransfer = true
                    if let channelId {
                        self.stored[txid]?.channelId = channelId
                    }
                }
            },
            unconfirmedActivities: { walletId in
                try self.lock.withLock {
                    if self.isDatabaseDown {
                        throw FakeFailure()
                    }
                    return self.stored.values.filter { !$0.confirmed && $0.doesExist && $0.walletId == walletId }.sorted { $0.txId < $1.txId }
                }
            },
            markRemoved: { activity in
                self.lock.withLock {
                    self.stored[activity.txId]?.doesExist = false
                    self.storedRemoved.append(activity.txId)
                }
            },
            shownAddresses: { self.shown.shown().addresses },
            takeTold: { self.shown.takeTold($0) },
            tell: { self.shown.tell(address: $0, sats: $1, listed: $2) },
            paidTo: { _, address in
                await self.duringPaidTo?()
                return try self.lock.withLock {
                    if self.isDatabaseDown {
                        throw FakeFailure()
                    }
                    return self.stored.values.filter { $0.txType == .received && $0.doesExist && $0.address == address }
                        .map { OnchainPaidActivity(txid: $0.txId, sats: $0.value, isSeen: $0.seenAt != nil) }
                }
            },
            loadFailures: { walletIndex in self.lock.withLock { self.storedFailures[walletIndex] ?? OnchainEventFailures() } },
            saveFailures: { walletIndex, failures in
                self.lock.withLock {
                    guard !self.failuresCannotBeSaved else { return false }
                    self.storedFailures[walletIndex] = failures
                    return true
                }
            },
            now: { self.now },
            elapsedTime: { self.lock.withLock { self.started.advanced(by: .seconds(self.elapsed)) } },
            refreshSweeps: {
                guard let calls = self.onRefreshSweeps?() else { return }
                self.lock.withLock { self.callsAtSweepRefresh.append(calls) }
            }
        )
    }

    var effects: OnchainEventEffects {
        OnchainEventEffects(
            listed: { txid, isConfirmed, isHistory, addresses in
                self.lock.withLock { self.storedListed.append((txid, isConfirmed, isHistory, addresses)) }
                self.onListed?(txid)
            },
            unlisted: { txid in self.lock.withLock { self.storedUnlisted.append(txid) } },
            notice: { notice in self.lock.withLock { self.storedNotices.append(notice) } }
        )
    }
}
