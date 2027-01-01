@testable import Bitkit
import BitkitCore
import Combine
import XCTest

/// Which of the wallet's payments count as open, and whether a new payment may pay what one of them still can.
final class OnchainOpenPaymentsTests: XCTestCase {
    private let one = String(repeating: "a1", count: 32)
    private let two = String(repeating: "b2", count: 32)
    private let three = String(repeating: "c3", count: 32)
    private let address = "bcrt1qrecipient"
    private let alice = String(repeating: "y", count: 52)
    private let bob = String(repeating: "o", count: 52)

    private var source: OpenPaymentsSource!
    private var defaults: MemoryDefaults!
    private var payments: OnchainOpenPayments!

    override func setUp() {
        source = OpenPaymentsSource()
        defaults = MemoryDefaults()
        payments = make()
    }

    private func make() -> OnchainOpenPayments {
        OnchainOpenPayments(environment: source.environment, defaults: defaults)
    }

    private func entry(
        _ txid: String, _ state: OnchainBroadcastEntry.State, _ kind: OnchainBroadcastEntry.Kind = .send, replaces: String? = nil, at: UInt64 = 1
    ) -> OnchainBroadcastEntry {
        OnchainBroadcastEntry(txid: txid, state: state, kind: kind, feeSats: 300, replacesTxid: replaces, createdAt: at)
    }

    private func attempt(
        _ txids: [String], status: OnchainSendAttempt.Status = .unknown, address: String? = nil, requestId: PaykitPaymentRequest.ID? = nil,
        orderId: String? = nil, contact: String? = nil
    ) -> OnchainSendAttempt {
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: requestId, orderId: orderId,
            address: address ?? self.address, amountSats: 1234, isMaxAmount: false, status: status, txid: txids.last
        )
        attempt.followupContext = OnchainSendFollowupContext(feeSats: 300, feeRate: 2, tags: [], contact: contact, createdAt: 1)
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainOutpoint(txid: String(repeating: "ef", count: 32), vout: 0)], satsPerVbyte: 2, paymentIdentity: nil,
            candidateTxids: txids
        )
        return attempt
    }

    private func activity(_ txid: String, address: String? = nil, contact: String? = nil, isTransfer: Bool = false) -> OnchainActivity {
        OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .sent, txId: txid, value: 1234, fee: 300, feeRate: 2,
            address: address ?? self.address, confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: isTransfer,
            doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: contact, createdAt: nil, updatedAt: nil,
            seenAt: nil
        )
    }

    private func requestId(_ id: String) -> PaykitPaymentRequest.ID {
        PaykitPaymentRequest.ID(paymentRequestId: id, counterparty: alice)
    }

    // MARK: - What is open

    func testOwnPaymentsThatNoServerIsKnownToHaveAreOpen() async {
        for kind in [OnchainBroadcastEntry.Kind.send, .sendAll, .feeBump] {
            source.entries = [entry(one, .dropped, kind, at: 1), entry(two, .unknown, kind, at: 2)]
            await payments.refresh()
            XCTAssertEqual(payments.list, [
                OnchainOpenPayment(txids: [two], txid: two, state: .unknown, source: .entry),
                OnchainOpenPayment(txids: [one], txid: one, state: .dropped, source: .entry),
            ], "\(kind), the newest first")
        }
        source.entries = [entry(one, .accepted), entry(two, .dropped, .cpfp), entry(three, .unknown, .cpfp)]
        await payments.refresh()
        XCTAssertEqual(payments.list, [])
    }

    func testTheVersionsOfAPaymentAreOneElementWithTheStateOfTheNewest() async {
        source.entries = [entry(two, .unknown, .feeBump, replaces: one, at: 1), entry(one, .dropped, at: 1)]
        await payments.refresh()
        XCTAssertEqual(payments.list, [OnchainOpenPayment(txids: [one, two], txid: two, state: .unknown, source: .entry)])

        // Two bumps of a transaction that has no record any more
        source.entries = [entry(two, .unknown, .feeBump, replaces: one, at: 2), entry(three, .dropped, .feeBump, replaces: one, at: 3)]
        await payments.refresh()
        XCTAssertEqual(payments.list, [OnchainOpenPayment(txids: [one, two, three], txid: three, state: .dropped, source: .entry)])
    }

    /// bitkit-core sorts by the second and then by the transaction.
    func testTheNewestVersionIsTheOneThatNoOtherReplacesInAnyOrder() async {
        let bump = entry(one, .unknown, .feeBump, replaces: two, at: 5)
        for entries in [[bump, entry(two, .dropped, at: 5)], [entry(two, .dropped, at: 5), bump], [bump, entry(two, .dropped, at: 9)]] {
            source.entries = entries
            await payments.refresh()
            XCTAssertEqual(payments.list, [OnchainOpenPayment(txids: [two, one], txid: one, state: .unknown, source: .entry)])
        }

        // The journal does not have the version that was replaced
        source.attempt = attempt([one])
        source.entries = [entry(one, .dropped, .feeBump, replaces: two, at: 5), entry(two, .unknown, at: 5)]
        await payments.refresh()
        XCTAssertEqual(payments.list, [OnchainOpenPayment(txids: [two, one], txid: one, state: .dropped, source: .attempt)])
    }

    func testTheAttemptKeepsAVersionThatOnlyARecordNames() async {
        source.attempt = attempt([one, three])
        source.entries = [entry(three, .dropped, .feeBump, replaces: two)]
        await payments.refresh()
        XCTAssertEqual(payments.list, [OnchainOpenPayment(txids: [two, one, three], txid: three, state: .dropped, source: .attempt)])

        // Also when only the list as it was before knows it
        source.entries = [entry(three, .dropped)]
        await payments.refresh()
        XCTAssertEqual(Set(payments.list.first?.txids ?? []), [one, two, three])
        XCTAssertEqual(payments.list.map(\.txid), [three])
    }

    func testVersionsStayOneElementWhenTheOneBetweenThemHasNoRecordAnyMore() async throws {
        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, .feeBump, replaces: one, at: 2)]
        await payments.refresh()
        let restarted = make()
        for list in try [XCTUnwrap(payments), restarted] {
            source.entries = [entry(one, .dropped, at: 1), entry(three, .unknown, .feeBump, replaces: two, at: 3)]
            await list.refresh()
            XCTAssertEqual(list.list, [OnchainOpenPayment(txids: [one, two, three], txid: three, state: .unknown, source: .entry)])
        }
        source.entries?[0] = entry(one, .accepted, at: 1)
        await payments.refresh()
        XCTAssertEqual(payments.list, [], "the first one is at the server")
    }

    func testABumpWithoutAnAnswerIsNotOpenWhileAnEarlierVersionIsAtTheServer() async {
        source.entries = [entry(one, .accepted, at: 1), entry(two, .unknown, .feeBump, replaces: one, at: 2)]
        await payments.refresh()
        XCTAssertEqual(payments.list, [])

        source.entries?.append(entry(three, .unknown, .feeBump, replaces: two, at: 3))
        await payments.refresh()
        XCTAssertEqual(payments.list, [], "nor a bump of that bump")

        source.entries = [entry(one, .accepted, at: 1), entry(two, .dropped, .feeBump, replaces: one, at: 2)]
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.txid), [two], "a dropped one stays")
    }

    func testAnAttemptAndItsRecordsAreOneElement() async {
        source.attempt = attempt([one, two])
        source.entries = [entry(one, .unknown, at: 1), entry(two, .dropped, .feeBump, replaces: one, at: 2), entry(three, .dropped, at: 3)]
        await payments.refresh()
        XCTAssertEqual(payments.list, [
            OnchainOpenPayment(txids: [three], txid: three, state: .dropped, source: .entry),
            OnchainOpenPayment(txids: [one, two], txid: two, state: .dropped, source: .attempt),
        ])

        // A version without a record does not hide what became of the newest one that has one
        source.attempt = attempt([one, two])
        source.entries = [entry(one, .dropped)]
        await payments.refresh()
        XCTAssertEqual(payments.list, [OnchainOpenPayment(txids: [one, two], txid: one, state: .dropped, source: .attempt)])
    }

    func testAnAttemptWithoutARecordIsOpenAndAnAcceptedOneIsNot() async {
        for status in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
            source.attempt = attempt([one], status: status)
            await payments.refresh()
            XCTAssertEqual(payments.list, [OnchainOpenPayment(txids: [one], txid: one, state: .unknown, source: .attempt)], "\(status)")
        }
        source.attempt = attempt([one], status: .accepted)
        await payments.refresh()
        XCTAssertEqual(payments.list, [])
    }

    func testTheCancelOfAnAttemptIsNotAPayment() async {
        source.attempt = attempt([one])
        source.attempt?.releaseTxid = two
        source.entries = [entry(one, .dropped), entry(two, .unknown, .sendAll, at: 2)]
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.txid), [one])

        // Once the attempt is closed only the details tell: the wallet lost the fee and nothing else
        source.attempt = nil
        source.entries = [entry(two, .dropped, .sendAll, at: 2)]
        source.details[two] = details(two, net: -300)
        await payments.refresh()
        XCTAssertEqual(payments.list, [])

        for (net, isComplete) in [(Int64(-301), true), (0, true), (-1534, true), (-300, false)] {
            source.details[two] = details(two, net: net, isComplete: isComplete)
            await payments.refresh()
            XCTAssertEqual(payments.list.map(\.txid), [two], "\(net) \(isComplete)")
        }
        source.details[two] = nil
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.txid), [two])
    }

    private func details(_ txid: String, net: Int64, isComplete: Bool = true) -> BitkitCore.TransactionDetails {
        BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: txid, amountSats: net,
            inputs: [TxInput(txid: one, vout: 0, scriptsig: "", witness: [], sequence: 0)],
            outputs: isComplete ? [TxOutput(scriptpubkey: "", scriptpubkeyType: nil, scriptpubkeyAddress: "bcrt1qown", value: 1000, n: 0)] : []
        )
    }

    func testTransfersStayInTheListWithAMark() async {
        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, at: 2), entry(three, .dropped, at: 3)]
        source.activities = [one: activity(one, isTransfer: true), two: activity(two, address: "bcrt1qexit"), three: activity(three)]
        source.exitAddresses = ["bcrt1qexit"]
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.txid), [three, two, one])
        XCTAssertEqual(payments.list.map(\.isTransfer), [false, true, true])

        source.entries = []
        for (attempt, isTransfer) in [
            (attempt([one], orderId: "order"), true), (attempt([one], address: "bcrt1qexit"), true),
            (attempt([one], address: "bcrt1qexit", requestId: requestId("r")), false), (attempt([one]), false),
        ] {
            source.activities = [:]
            source.attempt = attempt
            await payments.refresh()
            XCTAssertEqual(payments.list.map(\.isTransfer), [isTransfer], "\(attempt.address) \(attempt.orderId ?? "-")")
        }
    }

    // MARK: - Reading and the stored copy

    func testAFailedReadKeepsTheList() async {
        source.entries = [entry(one, .dropped)]
        await payments.refresh()
        source.entries = nil
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.state), [.dropped])

        source.entries = []
        source.attemptError = OnchainSendAttemptError.unresolved
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.txid), [one])

        source.attemptError = nil
        await payments.refresh()
        XCTAssertEqual(payments.list, [])
    }

    func testAnElementIsNoAttemptOnceTheJournalClosedItAlsoWhileTheWalletCannotBeRead() async {
        source.attempt = attempt([one], orderId: "order")
        source.entries = [entry(one, .dropped)]
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.source), [.attempt])

        source.entries = nil
        source.attempt = nil
        await payments.refresh()
        XCTAssertEqual(payments.list, [OnchainOpenPayment(txids: [one], txid: one, state: .dropped, source: .entry, isTransfer: true)])

        source.attempt = attempt([two])
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.txid), [two, one])
        XCTAssertEqual(payments.list.map(\.source), [.attempt, .entry])
    }

    func testTheStoredCopyIsUsedUntilTheWalletIsOpenAndReplacedByTheFirstRead() async {
        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, .feeBump, replaces: one, at: 2)]
        await payments.refresh()

        source.entries = nil
        let restarted = make()
        XCTAssertEqual(restarted.list, [OnchainOpenPayment(txids: [one, two], txid: two, state: .unknown, source: .entry)])
        source.attempt = attempt([three])
        await restarted.refresh()
        XCTAssertEqual(restarted.list.map(\.txid), [three, two], "with the attempt, which is in the journal")
        XCTAssertEqual(make().list.map(\.txid), [two], "nothing is stored before the wallet was read")

        source.attempt = nil
        source.entries = [entry(three, .unknown)]
        await restarted.refresh()
        XCTAssertEqual(restarted.list.map(\.txid), [three])
        XCTAssertEqual(make().list.map(\.txid), [three])

        source.entries = []
        await restarted.refresh()
        XCTAssertNil(defaults.data(forKey: OnchainOpenPayments.storedKey))
    }

    func testAnAttemptThatWasStoredIsNotListedTwiceBeforeTheWalletIsOpen() async {
        source.attempt = attempt([one])
        await payments.refresh()
        source.entries = nil
        source.attempt = attempt([one, two])
        let restarted = make()
        await restarted.refresh()
        XCTAssertEqual(restarted.list.map(\.txids), [[one, two]])
        XCTAssertEqual(restarted.list.map(\.source), [.attempt])
    }

    func testThatAnotherPaymentWasMadeStaysKnown() async {
        defaults.set(Data(#"[{"txids":["\#(one)"],"isAnotherMade":true}]"#.utf8), forKey: OnchainOpenPayments.storedKey)
        let restarted = make()
        XCTAssertEqual(restarted.list.map(\.isAnotherMade), [true])
        source.entries = [entry(one, .dropped, at: 1), entry(two, .unknown, .feeBump, replaces: one, at: 2), entry(three, .dropped, at: 3)]
        await restarted.refresh()
        XCTAssertEqual(restarted.list.map(\.txid), [three, two])
        XCTAssertEqual(restarted.list.map(\.isAnotherMade), [false, true])
        XCTAssertEqual(make().list.map(\.isAnotherMade), [false, true])
    }

    func testAStoredCopyThatCannotBeReadCountsAsNone() {
        defaults.set(Data("no".utf8), forKey: OnchainOpenPayments.storedKey)
        XCTAssertEqual(make().list, [])
    }

    func testNothingIsLeftForAnotherWalletAlsoFromAReadThatRuns() async {
        source.entries = [entry(one, .dropped)]
        await payments.refresh()
        payments.clear()
        XCTAssertEqual(payments.list, [])
        XCTAssertEqual(make().list, [])

        source.onEntries = { [payments] in payments?.clear() }
        await payments.refresh()
        XCTAssertEqual(payments.list, [])
        XCTAssertEqual(make().list, [])

        source.onEntries = nil
        source.isSameWallet = false
        await payments.refresh()
        XCTAssertEqual(payments.list, [], "a wipe began meanwhile")
    }

    /// It would wait for itself if the list were sent under its own lock.
    func testASubscriberMayCallBackIn() async {
        source.entries = [entry(one, .dropped)]
        let isBack = expectation(description: "both calls came back")
        isBack.expectedFulfillmentCount = 2
        var lists: [[String]] = []
        let subscription = payments.publisher.dropFirst().sink { [payments] list in
            lists.append(list.map(\.txid))
            _ = payments?.list
            payments?.clear()
        }
        // Not awaited here, so that a call that hangs fails the test and not the run
        Task.detached { [payments] in
            await payments?.refresh()
            isBack.fulfill()
            payments?.clear()
            isBack.fulfill()
        }
        let result = await XCTWaiter().fulfillment(of: [isBack], timeout: 5)
        // The lock would hold the rest of the test too
        guard result == .completed else { return XCTFail("a call waits for the lock") }
        XCTAssertEqual(lists, [[one], []])
        XCTAssertEqual(payments.list, [])
        subscription.cancel()
    }

    // MARK: - Conflicts

    /// One open payment of the activity's kind, and the answer for `payment`.
    private func conflict(_ payment: OnchainNewPayment, earlier: OnchainActivity?) async -> OnchainPaymentConflict {
        source.entries = [entry(one, .dropped)]
        source.activities = earlier.map { [one: $0] } ?? [:]
        await payments.refresh()
        return await payments.conflict(with: payment)
    }

    private var open: OnchainOpenPayment {
        OnchainOpenPayment(txids: [one], txid: one, state: .dropped, source: .entry)
    }

    func testTheRulesOfAConflictInTheirOrder() async {
        let elsewhere = "bcrt1qelsewhere"
        let cases: [(String, OnchainNewPayment, OnchainActivity?, OnchainPaymentConflict)] = [
            ("the same request, whatever else differs", .init(address: elsewhere, contact: bob, requestId: requestId("r1")),
             activity(one, contact: alice), .same(open)),
            ("the same request without an activity", .init(requestId: requestId("r1")), nil, .same(open)),
            ("the same address, whatever the contact", .init(address: address, contact: bob), activity(one, contact: alice), .same(open)),
            ("a segwit address in upper case", .init(address: address.uppercased()), activity(one), .same(open)),
            ("the same contact at another address", .init(address: elsewhere, contact: alice), activity(one, contact: alice), .same(open)),
            ("another contact", .init(address: elsewhere, contact: bob), activity(one, contact: alice), .other),
            ("another request of another contact", .init(address: elsewhere, contact: bob, requestId: requestId("r2")),
             activity(one, contact: alice), .other),
            ("no contact on the new payment", .init(address: elsewhere), activity(one, contact: alice), .unknown(open)),
            ("no contact on the earlier one", .init(address: elsewhere, contact: bob), activity(one), .unknown(open)),
            ("a Lightning invoice", .init(), activity(one, contact: alice), .unknown(open)),
            ("no activity", .init(address: address, contact: alice), nil, .unknown(open)),
        ]
        for (name, payment, earlier, expected) in cases {
            // Its payee counts as a contact
            source.requests = payment.requestId == nil ? [:] : [one: [requestId("r1")]]
            let result = await conflict(payment, earlier: earlier)
            XCTAssertEqual(result, expected, name)
        }
    }

    func testAnOldFormatAddressIsComparedAsWritten() async {
        let result = await conflict(.init(address: "MABC"), earlier: activity(one, address: "mabc"))
        XCTAssertEqual(result, .unknown(open))
    }

    func testEveryVersionOfAPaymentIsCompared() async {
        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, .feeBump, replaces: one, at: 2)]
        source.activities = [one: activity(one, contact: alice), two: activity(two, address: "Loading...")]
        await payments.refresh()
        let byAddress = await payments.conflict(with: .init(address: address))
        let byContact = await payments.conflict(with: .init(contact: alice))
        XCTAssertEqual(byAddress, .same(payments.list[0]))
        XCTAssertEqual(byContact, .same(payments.list[0]))
    }

    func testTheAttemptTellsItsAddressContactAndRequest() async {
        source.attempt = attempt([one], requestId: requestId("r1"), contact: alice)
        await payments.refresh()
        let expected = OnchainPaymentConflict.same(OnchainOpenPayment(txids: [one], txid: one, state: .unknown, source: .attempt))
        for payment in [OnchainNewPayment(address: address), .init(contact: alice), .init(requestId: requestId("r1"))] {
            let result = await payments.conflict(with: payment)
            XCTAssertEqual(result, expected, "\(payment)")
        }
        let other = await payments.conflict(with: .init(address: "bcrt1qelsewhere", contact: bob))
        XCTAssertEqual(other, .other)
    }

    func testThePayeeOfTheRequestOfAnOpenPaymentIsItsContact() async {
        source.requests = [one: [requestId("r1")]]
        let elsewhere = "bcrt1qelsewhere"
        let same = await conflict(.init(address: elsewhere, contact: alice), earlier: activity(one))
        XCTAssertEqual(same, .same(open))
        let other = await conflict(.init(address: elsewhere, contact: bob), earlier: activity(one))
        XCTAssertEqual(other, .other)
        let unknown = await conflict(.init(address: elsewhere), earlier: activity(one))
        XCTAssertEqual(unknown, .unknown(open))

        source.requests = [:]
        source.attempt = attempt([one], requestId: requestId("r1"))
        await payments.refresh()
        let ofAttempt = await payments.conflict(with: .init(address: elsewhere, contact: alice))
        XCTAssertEqual(ofAttempt, .same(payments.list[0]))
    }

    func testOfSeveralOpenPaymentsTheSameComesBeforeUnknownBeforeOther() async {
        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, at: 2), entry(three, .dropped, at: 3)]
        source.activities = [one: activity(one, contact: alice), two: activity(two, address: "bcrt1qtwo"), three: activity(three, contact: bob)]
        await payments.refresh()
        let same = await payments.conflict(with: .init(contact: alice))
        XCTAssertEqual(same, .same(payments.list[2]))
        let carol = String(repeating: "n", count: 52)
        let unknown = await payments.conflict(with: .init(contact: carol))
        XCTAssertEqual(unknown, .unknown(payments.list[1]))

        source.activities[two] = activity(two)
        await payments.refresh()
        let newest = await payments.conflict(with: .init(address: address))
        XCTAssertEqual(newest, .same(payments.list[0]), "the newest of those with one result")
    }

    func testTransfersAreNotComparedAndNothingOpenIsNoConflict() async {
        let nothing = await payments.conflict(with: .init(address: address))
        XCTAssertEqual(nothing, .none)
        let transfer = await conflict(.init(address: address), earlier: activity(one, isTransfer: true))
        XCTAssertEqual(transfer, .none)
    }

    func testAClosedWalletAnswersFromTheStoredCopy() async {
        source.entries = [entry(one, .dropped)]
        await payments.refresh()
        source.entries = nil
        source.activities = [one: activity(one)]
        let reads = source.entryReads
        let restarted = make()
        for _ in 1 ... 2 {
            let result = await restarted.conflict(with: .init(address: address))
            XCTAssertEqual(result, .same(OnchainOpenPayment(txids: [one], txid: one, state: .unknown, source: .entry)))
        }
        XCTAssertEqual(source.entryReads, reads + 1, "the records are read before the first answer only")
    }

    func testAnAttemptOfTheLastRunIsKnownBeforeTheFirstRead() async {
        source.entries = nil
        source.attempt = attempt([one])
        let result = await payments.conflict(with: .init(address: address))
        XCTAssertEqual(result, .same(OnchainOpenPayment(txids: [one], txid: one, state: .unknown, source: .attempt)))
    }

    // MARK: - A payment that nobody sees

    func testAPaymentThatNobodySeesIsComparedWithWhatIsReadNow() async throws {
        source.entries = []
        await payments.refresh()
        source.entries = [entry(one, .dropped)]
        source.activities = [one: activity(one, contact: alice)]
        let result = try await payments.unattendedConflict(with: .init(contact: alice))
        XCTAssertEqual(result, .same(open))
        let other = try await payments.unattendedConflict(with: .init(contact: bob))
        XCTAssertEqual(other, .other)
    }

    func testAPaymentThatNobodySeesFailsWhenARecordCannotBeRead() async {
        struct Unreadable: Error {}
        source.entries = [entry(one, .dropped)]
        let payment = OnchainNewPayment(contact: alice)

        func assertThrows(_ what: String) async {
            do {
                let result = try await payments.unattendedConflict(with: payment)
                XCTFail("\(what): \(result)")
            } catch {}
        }

        source.attemptError = Unreadable()
        await assertThrows("the journal")
        source.attemptError = nil
        source.requestsError = Unreadable()
        await assertThrows("the proofs")
        source.requestsError = nil
        source.activityError = Unreadable()
        await assertThrows("the activity")
        source.activityError = nil

        source.entries = nil
        defaults.set(Data("no".utf8), forKey: OnchainOpenPayments.storedKey)
        payments = make()
        await assertThrows("the wallet and its copy")
        source.isSameWallet = false
        await assertThrows("a wipe that runs")
    }

    /// As after an update from a version without the list, with a dropped payment in the wallet.
    func testBeforeTheFirstReadOfTheWalletOnlyAPaymentThatSomebodySeesGoesOn() async throws {
        let payment = OnchainNewPayment(contact: alice)
        func assertUnreadable(_ what: String) async throws {
            do {
                let result = try await payments.unattendedConflict(with: payment)
                XCTFail("\(what): \(result)")
            } catch is OnchainOpenPaymentsUnreadable {}
        }
        source.entries = nil
        try await assertUnreadable("never read")
        let seen = await payments.conflict(with: payment)
        XCTAssertEqual(seen, .none)

        source.entries = []
        await payments.refresh()
        source.entries = nil
        payments = make()
        let result = try await payments.unattendedConflict(with: payment)
        XCTAssertEqual(result, .none, "read once, and nothing was open")

        payments.clear()
        try await assertUnreadable("another wallet")
    }

    // MARK: - Notes

    func testAReplacedPaymentDoesNotCountWhileTheNewOneCanGoThrough() async {
        source.activities = [one: activity(one, contact: alice)]
        for state in [OnchainBroadcastEntry.State.unknown, .accepted] {
            source.entries = [entry(one, .dropped, at: 1)]
            payments = make()
            await payments.refresh()
            payments.markReplaced(txids: [one], by: two.uppercased())
            source.entries = [entry(one, .dropped, at: 1), entry(two, state, at: 2)]
            source.activities[two] = activity(two, address: "bcrt1qelsewhere", contact: bob)
            await payments.refresh()
            let replaced = payments.list.first { $0.txid == one }
            XCTAssertEqual(replaced?.isReplaced, true, "\(state)")
            let result = await payments.conflict(with: .init(contact: alice))
            XCTAssertNotEqual(result, replaced.map { .same($0) }, "\(state)")
            let dropped = await payments.dropped(toPersonOf: .init(contact: alice))
            XCTAssertEqual(dropped, [], "\(state)")
        }
    }

    /// The new payment's hand-over failed, or the app ended before it.
    func testTheNoteOfAReplacementThatWasNeverSentDoesNothing() async {
        source.entries = [entry(one, .dropped)]
        source.activities = [one: activity(one, contact: alice)]
        await payments.refresh()
        payments.markReplaced(txids: [one], by: two)
        XCTAssertEqual(payments.list.first?.isReplaced, true)

        source.attempt = attempt([two], address: "bcrt1qelsewhere")
        await payments.refresh()
        XCTAssertEqual(payments.list.first { $0.txid == one }?.isReplaced, true, "the journal has it")

        source.attempt = nil
        await payments.refresh()
        XCTAssertEqual(payments.list.first?.isReplaced, false)
        let result = await payments.conflict(with: .init(contact: alice))
        guard case let .same(open) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(open.txid, one)
    }

    func testAReplacementCountsByItsFeeBumpAndNoLongerOnceItIsDropped() async {
        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, at: 2), entry(three, .accepted, .feeBump, replaces: two, at: 3)]
        await payments.refresh()
        payments.markReplaced(txids: [one], by: two)
        await payments.refresh()
        XCTAssertEqual(payments.list.first { $0.txid == one }?.isReplaced, true)

        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, at: 2)]
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.isReplaced), [false, false])
        XCTAssertEqual(payments.list.map(\.txid), [two, one], "the newer one is named first")
    }

    /// The app can have ended between the note and the hand-over, and only the wallet's records tell.
    func testAReplacedPaymentCountsAsOpenWhileTheWalletIsClosed() async throws {
        source.entries = [entry(one, .dropped)]
        source.activities = [one: activity(one, contact: alice)]
        await payments.refresh()
        payments.markReplaced(txids: [one], by: two)

        source.entries = nil
        payments = make()
        for isRead in [false, true] {
            if isRead {
                await payments.refresh()
            }
            let result = await payments.conflict(with: .init(contact: alice))
            guard case let .same(open) = result else { return XCTFail("\(result)") }
            XCTAssertEqual(open.txid, one)
        }
        do {
            let result = try await payments.unattendedConflict(with: .init(contact: alice))
            XCTFail("\(result)")
        } catch is OnchainOpenPaymentsUnreadable {}

        // The records tell that it was sent
        source.entries = [entry(one, .dropped, at: 1), entry(two, .accepted, at: 2)]
        let sent = try await payments.unattendedConflict(with: .init(contact: alice))
        XCTAssertEqual(sent, .none)
    }

    func testTheNoteOfAReplacementThatWasNeverSentIsRemoved() async throws {
        source.entries = [entry(one, .dropped)]
        source.activities = [one: activity(one, contact: alice)]
        await payments.refresh()
        payments.markReplaced(txids: [one], by: two)
        source.attempt = attempt([two])
        await payments.refresh()
        XCTAssertEqual(payments.list.first { $0.txid == one }?.replacedBy, [two], "the journal has it")
        source.attempt = nil
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.replacedBy), [[]])

        // So the stored copy does for a payment that nobody sees
        source.entries = nil
        payments = make()
        let result = try await payments.unattendedConflict(with: .init(contact: alice))
        guard case let .same(open) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(open.txid, one)
    }

    /// The journal gets the newer payment and the note while a read runs that has read the journal before.
    func testANoteMadeWhileAReadRunsStays() async {
        source.entries = [entry(one, .dropped)]
        await payments.refresh()
        source.onEntries = { [self] in
            source.attempt = attempt([two])
            payments.markReplaced(txids: [one], by: two)
        }
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.replacedBy), [[two]])
        XCTAssertEqual(payments.list.map(\.isReplaced), [true])
        source.onEntries = nil
        await payments.refresh()
        XCTAssertEqual(payments.list.first { $0.txid == one }?.isReplaced, true)
    }

    /// A retry of the newer payment at another fee need not name the transaction it stands for.
    func testAReplacementCountsByItsRetryAlsoOnceTheSendIsClosed() async {
        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, at: 2)]
        await payments.refresh()
        payments.markReplaced(txids: [one], by: two)
        source.attempt = attempt([two, three])
        await payments.refresh()
        XCTAssertEqual(payments.list.first { $0.txid == one }?.isReplaced, true, "the retry is about to be handed over")

        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, at: 2), entry(three, .accepted, at: 3)]
        source.attempt = nil
        await payments.refresh()
        XCTAssertEqual(payments.list.first { $0.txid == one }?.isReplaced, true)

        source.entries = [entry(one, .dropped, at: 1), entry(three, .dropped, at: 3)]
        await payments.refresh()
        XCTAssertEqual(payments.list.first { $0.txid == one }?.isReplaced, false, "both can go through again")
    }

    func testANoteThatAnotherPaymentWasMadeIsStoredAtOnce() async {
        source.entries = [entry(one, .dropped)]
        await payments.refresh()
        payments.markAnotherMade(txids: [one])
        XCTAssertEqual(payments.list.map(\.isAnotherMade), [true])
        XCTAssertEqual(make().list.map(\.isAnotherMade), [true])
        payments.markAnotherMade(txids: [two])
        XCTAssertEqual(payments.list.count, 1)
    }

    func testANoteThatIsTakenBackStaysAwayAlsoFromAReadThatRuns() async {
        source.entries = [entry(one, .dropped)]
        await payments.refresh()
        XCTAssertEqual(payments.markAnotherMade(txids: [one]), [one])
        XCTAssertEqual(payments.markAnotherMade(txids: [one]), [], "it had the note")
        // The list as it was before is what counts while the wallet is closed
        source.entries = nil
        source.onEntries = { [payments, one] in payments?.unmarkAnotherMade(txids: [one]) }
        await payments.refresh()
        XCTAssertEqual(payments.list.map(\.isAnotherMade), [false])
        XCTAssertEqual(make().list.map(\.isAnotherMade), [false])
    }

    func testTheNoteOfAHeldRequestIsTheLatestAndEndsWithTheRequestOrTheWallet() {
        payments.noteHeldRequest(requestId("r1"), for: OnchainOpenPayment(txids: [one], txid: one, state: .dropped, source: .entry))
        payments.noteHeldRequest(requestId("r1"), for: OnchainOpenPayment(txids: [two], txid: two, state: .dropped, source: .entry))
        payments.noteHeldRequest(requestId("r2"), for: OnchainOpenPayment(txids: [one], txid: one, state: .dropped, source: .entry))
        XCTAssertEqual(make().heldRequestTxid(requestId("r1")), two)
        payments.keepHeldRequests([requestId("r2")])
        XCTAssertNil(payments.heldRequestTxid(requestId("r1")))
        XCTAssertEqual(payments.heldRequestTxid(requestId("r2")), one)

        payments.noteReplacedRequest(requestId("r1"), txids: [one], by: two)
        XCTAssertNotNil(defaults.data(forKey: OnchainOpenPayments.replacedRequestsKey))
        payments.clear()
        XCTAssertNil(payments.heldRequestTxid(requestId("r2")))
        XCTAssertNil(defaults.data(forKey: OnchainOpenPayments.replacedRequestsKey))
    }

    func testTheNoteOfARequestPaidByHandIsForItsPeriodAndEndsWithTheRequestOrTheWallet() {
        let january = PaykitPaymentRequest.ID(paymentRequestId: "r1", counterparty: "p", billingPeriodStartsAt: Date(timeIntervalSince1970: 1000.5))
        let february = PaykitPaymentRequest.ID(paymentRequestId: "r1", counterparty: "p", billingPeriodStartsAt: Date(timeIntervalSince1970: 2000))
        payments.notePaidByHand(january)
        payments.notePaidByHand(requestId("r2"))
        XCTAssertTrue(try make().isPaidByHand(january))
        XCTAssertFalse(try payments.isPaidByHand(february))
        payments.keepHeldRequests([])
        XCTAssertTrue(try payments.isPaidByHand(january), "it is only being paid, and can come back")
        payments.forgetPaidByHand([january, february])
        XCTAssertFalse(try payments.isPaidByHand(january))
        XCTAssertTrue(try payments.isPaidByHand(requestId("r2")))
        payments.clear()
        XCTAssertFalse(try make().isPaidByHand(requestId("r2")))
    }

    func testNotesOfRequestsPaidByHandThatCannotBeReadAreNotTakenForNone() {
        let unreadable = Data("[{".utf8)
        defaults.set(unreadable, forKey: OnchainOpenPayments.requestsPaidByHandKey)
        XCTAssertThrowsError(try payments.isPaidByHand(requestId("r1")))
        payments.notePaidByHand(requestId("r1"))
        payments.forgetPaidByHand([requestId("r1")])
        XCTAssertEqual(defaults.data(forKey: OnchainOpenPayments.requestsPaidByHandKey), unreadable)
        payments.clear()
        XCTAssertFalse(try payments.isPaidByHand(requestId("r1")))
    }

    func testTheOpenTransferIsOneToSpendingAndNoExitFunding() async {
        source.exitAddresses = ["bcrt1qexit"]
        source.entries = [entry(one, .dropped, at: 1), entry(two, .dropped, at: 2)]
        source.activities = [one: activity(one, isTransfer: true), two: activity(two, address: "bcrt1qexit")]
        let transfer = await payments.openTransfer()
        XCTAssertEqual(transfer?.txid, one)
        source.activities[one] = nil
        await payments.refresh()
        let none = await payments.openTransfer()
        XCTAssertNil(none)
    }
}

/// What the open payments are read from, set by the test between two reads.
final class OpenPaymentsSource: @unchecked Sendable {
    /// Nil while the wallet is closed.
    var entries: [OnchainBroadcastEntry]? = []
    var onEntries: (() -> Void)?
    var entryReads = 0
    var attempt: OnchainSendAttempt?
    var attemptError: Error?
    var activities: [String: OnchainActivity] = [:]
    var details: [String: BitkitCore.TransactionDetails] = [:]
    var exitAddresses: Set<String> = []
    var requests: [String: Set<PaykitPaymentRequest.ID>] = [:]
    var requestsError: Error?
    var activityError: Error?
    var isSameWallet = true

    var environment: OnchainOpenPaymentsEnvironment {
        OnchainOpenPaymentsEnvironment(
            entries: {
                self.entryReads += 1
                self.onEntries?()
                guard let entries = self.entries else { throw OnchainWalletNotOpen() }
                return entries
            },
            attempt: {
                if let error = self.attemptError {
                    throw error
                }
                return self.attempt
            },
            activity: {
                if let error = self.activityError {
                    throw error
                }
                return self.activities[$0]
            },
            details: { self.details[$0] },
            exitAddresses: { self.exitAddresses },
            requestIds: { txids in
                if let error = self.requestsError {
                    throw error
                }
                return txids.reduce(into: []) { $0.formUnion(self.requests[$1] ?? []) }
            },
            sameWallet: { { self.isSameWallet } }
        )
    }
}
