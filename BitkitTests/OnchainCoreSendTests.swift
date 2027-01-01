@testable import Bitkit
import BitkitCore
import os
import XCTest

/// Nothing follows the payment.
private let notFollowed: @Sendable (String) async throws -> OnchainHandedOn = { _ in OnchainHandedOn() }

/// Sending through bitkit-core's wallet on a stand-in for it: when "nothing was sent" is said, what the wallet's
/// records mean for a payment, and what a retry, a cancel and a boost build.
final class OnchainCoreSendTests: XCTestCase {
    private let original = String(repeating: "a1", count: 32)
    private let second = String(repeating: "b2", count: 32)
    private let third = String(repeating: "c3", count: 32)
    private let parent = String(repeating: "ef", count: 32)
    private let address = "bcrt1qrecipient"

    private var wallet: FakeOnchainWallet!
    private var open: OpenFlag!
    private var details: [String: BitkitCore.TransactionDetails] = [:]
    private var memory: OnchainSpenderMemory!
    /// The transactions whose stored details were read, in order.
    private var reads: LinkLog!
    /// One entry per sync asked for after a rebroadcast.
    private var syncs: LinkLog!

    override func setUp() async throws {
        wallet = FakeOnchainWallet(name: "wallet", log: CallLog())
        open = OpenFlag()
        details = [:]
        memory = OnchainSpenderMemory()
        reads = LinkLog()
        syncs = LinkLog()
    }

    private var send: OnchainCoreSend {
        let open = open!
        let details = details
        let reads = reads!
        let syncs = syncs!
        return OnchainCoreSend(
            wallet: wallet, isOpen: { open.value }, cancelAddress: { _ in "bcrt1qown" },
            storedDetails: { txid in
                reads.add(txid, [])
                return details[txid.lowercased()]
            },
            spenderMemory: memory,
            requestSync: { syncs.add("sync", []) }
        )
    }

    private var coin: OnchainOutpoint {
        OnchainOutpoint(txid: parent, vout: 0)
    }

    private func row(
        _ txid: String, _ state: OnchainBroadcastState, kind: OnchainBroadcastKind = .send, replaces: String? = nil, fee: UInt64 = 500,
        createdAt: UInt64 = 1
    ) -> OnchainPendingBroadcast {
        OnchainPendingBroadcast(
            txid: txid, state: state, kind: kind, feeSats: fee, replacesTxid: replaces, createdAt: createdAt, lastAttemptAt: createdAt,
            attempts: 1
        )
    }

    private func attempt(
        candidates: [String]? = nil, rates: [UInt32] = [2], fees: [UInt64] = [500], amount: UInt64 = 1234, isMaxAmount: Bool = false
    ) -> OnchainSendAttempt {
        let candidates = candidates ?? [original]
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil, address: address,
            amountSats: amount, isMaxAmount: isMaxAmount, status: .unknown, txid: candidates.last
        )
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [coin], satsPerVbyte: rates[0], paymentIdentity: nil, candidateTxids: candidates,
            candidateFeeRates: Dictionary(uniqueKeysWithValues: zip(candidates, rates + Array(repeating: rates[0], count: candidates.count))),
            candidateFeeSats: Dictionary(uniqueKeysWithValues: zip(candidates, fees + Array(repeating: fees[0], count: candidates.count)))
        )
        return attempt
    }

    private func prepared(_ built: FakePreparedSend = FakePreparedSend()) async throws -> Bitkit.PreparedOnchainSend {
        wallet.onPrepare = { _ in built }
        return try await send.prepareSend(address: address, amountSats: 1234, satsPerVByte: 1, utxos: nil, deadline: nil)
    }

    private func assertNotSent(
        _ work: () async throws -> OnchainSendOutcome, file: StaticString = #filePath, line: UInt = #line,
        _ check: (Error) -> Void = { _ in }
    ) async {
        do {
            let outcome = try await work()
            XCTFail("\(outcome)", file: file, line: line)
        } catch let notSent as PreparedOnchainSendNotSubmitted {
            check(notSent.underlying)
        } catch {
            XCTFail("the outcome stayed unknown: \(error)", file: file, line: line)
        }
    }

    private func assertNotKnown(_ work: () async throws -> OnchainSendOutcome, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let outcome = try await work()
            XCTFail("\(outcome)", file: file, line: line)
        } catch is PreparedOnchainSendNotSubmitted {
            XCTFail("reported that nothing was sent", file: file, line: line)
        } catch {}
    }

    // MARK: - Outcomes of a broadcast

    func testAcceptedAndUnknownAreReturnedWithTheTransaction() async throws {
        let accepted = try await prepared().broadcast()
        XCTAssertEqual(accepted, .accepted(txid: String(repeating: "ab", count: 32)))

        let built = FakePreparedSend()
        built.result = .unknown(txid: built.id, feeSats: 500)
        let unknown = try await prepared(built).broadcast()
        XCTAssertEqual(unknown, .unknown(txid: built.id))
    }

    func testARefusalByTheServerMeansNothingWasSent() async throws {
        let built = FakePreparedSend()
        built.result = .rejected(txid: built.id, reason: .feeTooLow)
        let send = try await prepared(built)
        await assertNotSent(send.broadcast) { error in
            guard case .refused = Bitkit.OnchainError.of(error)?.kind else { return XCTFail("\(error)") }
        }
    }

    func testAnErrorMeansNothingWasSentOnlyWhenTheWalletHasNeitherRecordNorTransaction() async throws {
        let built = FakePreparedSend()
        built.broadcastError = OnchainWalletError.Connection(reason: "refused")
        wallet.listedTransactions = []
        let send = try await prepared(built)
        await assertNotSent(send.broadcast) { XCTAssertEqual(Bitkit.OnchainError.of($0)?.kind, .connection) }
    }

    func testAnErrorWithARecordIsNotKnown() async throws {
        let built = FakePreparedSend()
        built.broadcastError = OnchainWalletError.Timeout
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(built.id.uppercased(), .unknown)]
        let send = try await prepared(built)
        await assertNotKnown(send.broadcast)
    }

    func testAnErrorWithAListedTransactionIsNotKnown() async throws {
        let built = FakePreparedSend()
        built.broadcastError = OnchainWalletError.Timeout
        wallet.listedTransactions = [FakeOnchainWallet.transaction(built.id)]
        let send = try await prepared(built)
        await assertNotKnown(send.broadcast)
    }

    func testAnErrorWhoseReadFailsIsNotKnown() async throws {
        for failsRecords in [true, false] {
            let built = FakePreparedSend()
            built.broadcastError = OnchainWalletError.Connection(reason: "refused")
            wallet.listedTransactions = []
            wallet.listBroadcastsError = failsRecords ? OnchainWalletError.Internal(reason: "store") : nil
            wallet.listTransactionsError = failsRecords ? nil : OnchainWalletError.Internal(reason: "store")
            let send = try await prepared(built)
            await assertNotKnown(send.broadcast)
        }
    }

    func testAnErrorAfterTheWalletChangedIsNotKnown() async throws {
        let built = FakePreparedSend()
        built.broadcastError = OnchainWalletError.WalletStopped
        built.onBroadcast = { [open] in open?.value = false }
        wallet.listedTransactions = []
        let send = try await prepared(built)
        await assertNotKnown(send.broadcast)
    }

    /// Both lists come back empty although the wallet closed: the check after the read has to notice it by itself.
    func testAnErrorIsNotKnownWhenTheWalletClosesDuringEitherReadAfterIt() async throws {
        for closesDuring in FakeOnchainWallet.ListRead.allCases {
            open.value = true
            let built = FakePreparedSend()
            built.broadcastError = OnchainWalletError.Connection(reason: "refused")
            wallet.listedTransactions = []
            wallet.broadcastRecords = []
            wallet.onListRead = {
                [open] in if $0 == closesDuring {
                    open?.value = false
                }
            }
            let send = try await prepared(built)
            await assertNotKnown(send.broadcast)
            XCTAssertFalse(open.value, "\(closesDuring) was not read")
        }
    }

    func testAnObjectThatIsAlreadyBeingBroadcastIsNotKnown() async throws {
        let built = FakePreparedSend()
        built.broadcastError = OnchainWalletError.PreparedSendAlreadyBroadcast
        wallet.listedTransactions = []
        let send = try await prepared(built)
        await assertNotKnown(send.broadcast)
    }

    func testAWalletThatChangedBeforeTheBroadcastSendsNothing() async throws {
        let built = FakePreparedSend()
        let send = try await prepared(built)
        open.value = false
        await assertNotSent(send.broadcast) { XCTAssertTrue($0 is OnchainWalletNotOpen) }
        XCTAssertEqual(built.broadcasts, 0)
    }

    func testADeadlineThatPassedBeforeTheBroadcastSendsNothing() async throws {
        let built = FakePreparedSend()
        wallet.onPrepare = { _ in built }
        let deadline = PaykitPreciseInstant(date: Date().addingTimeInterval(0.2))
        let send = try await send.prepareSend(address: address, amountSats: 1234, satsPerVByte: 1, utxos: nil, deadline: deadline)
        try await Task.sleep(for: .milliseconds(400))
        await assertNotSent(send.broadcast)
        XCTAssertEqual(built.broadcasts, 0)
    }

    func testTwoCallersOfOnePreparedSendGetOneBroadcastAndOneResult() async throws {
        let built = FakePreparedSend()
        let hold = Hold()
        built.onBroadcast = { await hold.wait() }
        let send = try await prepared(built)
        async let first = send.broadcast()
        async let second = send.broadcast()
        await hold.waitUntilReached()
        hold.release()
        let outcomes = try await [first, second]
        XCTAssertEqual(outcomes, [.accepted(txid: built.id), .accepted(txid: built.id)])
        XCTAssertEqual(built.broadcasts, 1)
    }

    func testACancelledCallerStillGetsTheWalletsOutcome() async throws {
        let built = FakePreparedSend()
        let hold = Hold()
        built.onBroadcast = { await hold.wait() }
        let send = try await prepared(built)
        let caller = Task { try await send.broadcast() }
        await hold.waitUntilReached()
        caller.cancel()
        hold.release()
        let outcome = try await caller.value
        XCTAssertEqual(outcome, .accepted(txid: built.id))
    }

    func testReleaseCancelsThePreparedSendInTheWallet() async throws {
        let built = FakePreparedSend()
        let send = try await prepared(built)
        await send.release()
        XCTAssertEqual(built.cancels, 1)
        XCTAssertEqual(built.broadcasts, 0)
    }

    // MARK: - Fee rates

    func testOneSatPerVByteIs250SatPerKwu() async throws {
        _ = try await send.prepareSend(address: address, amountSats: 1234, satsPerVByte: 1, utxos: [coin], deadline: nil)
        _ = try await send.prepareSendAll(address: address, satsPerVByte: 3, utxos: nil, deadline: nil)
        XCTAssertEqual(wallet.prepares, ["send \(address) 1234 @250 [\(parent):0]", "sendAll \(address) @750 nil"])
    }

    // MARK: - Boost

    func testABoostReportsAcceptedAndUnknown() async throws {
        let bump = FakePreparedSend()
        wallet.onPrepare = { _ in bump }
        let accepted = try await send.prepareBumpFeeByRbf(txid: original, satsPerVByte: 4).sendBoost(handOn: notFollowed)
        XCTAssertEqual(accepted, .accepted(txid: bump.id))

        let child = FakePreparedSend()
        child.result = .unknown(txid: child.id, feeSats: 300)
        wallet.onPrepare = { _ in child }
        let unknown = try await send.prepareAccelerateByCpfp(txid: original, satsPerVByte: 5).sendBoost()
        XCTAssertEqual(unknown, .unknown(txid: child.id))
        XCTAssertEqual(wallet.prepares, ["bump \(original) @1000", "child \(original) @1250 nil"])
        XCTAssertEqual(bump.cancels + child.cancels, 0)
    }

    func testABoostWhoseErrorLeavesARecordOrCannotBeReadIsUnknown() async throws {
        for leavesRecord in [true, false] {
            let bump = FakePreparedSend()
            bump.broadcastError = OnchainWalletError.Timeout
            wallet.onPrepare = { _ in bump }
            wallet.listedTransactions = []
            wallet.broadcastRecords = leavesRecord ? [row(bump.id, .unknown, kind: .feeBump, replaces: original)] : []
            wallet.listBroadcastsError = leavesRecord ? nil : OnchainWalletError.Internal(reason: "store")
            let outcome = try await send.prepareBumpFeeByRbf(txid: original, satsPerVByte: 4).sendBoost(handOn: notFollowed)
            XCTAssertEqual(outcome, .unknown(txid: bump.id))
            XCTAssertEqual(bump.cancels, 0, "A boost that may be out keeps its coins")
        }
    }

    func testABoostThatWasNotSentThrowsAndFreesItsCoins() async {
        let refused = FakePreparedSend()
        refused.result = .rejected(txid: refused.id, reason: .conflict)
        let failed = FakePreparedSend()
        failed.broadcastError = OnchainWalletError.Connection(reason: "refused")
        wallet.listedTransactions = []
        for (index, built) in [refused, failed].enumerated() {
            wallet.onPrepare = { _ in built }
            await assertNotSent {
                index == 0 ? try await self.send.prepareBumpFeeByRbf(txid: self.original, satsPerVByte: 4).sendBoost(handOn: notFollowed)
                    : try await self.send.prepareAccelerateByCpfp(txid: self.original, satsPerVByte: 4).sendBoost()
            }
            XCTAssertEqual(built.cancels, 1)
        }
    }

    /// The new ID is saved before the broadcast. When that fails nothing is sent, and what was saved is told how a
    /// broadcast that did not go out ended.
    func testABoostHandsItsTransactionOnBeforeItIsSent() async throws {
        let told = OSAllocatedUnfairLock<[String]>(initialState: [])
        let bump = FakePreparedSend()
        bump.onBroadcast = { told.withLock { $0.append("sent") } }
        wallet.onPrepare = { _ in bump }
        let handOn: @Sendable (String) async throws -> OnchainHandedOn = { txid in
            told.withLock { $0.append(txid) }
            return OnchainHandedOn(
                onNotSent: { told.withLock { $0.append("not sent") } }, onRefused: { told.withLock { $0.append("refused") } }
            )
        }
        _ = try await send.prepareBumpFeeByRbf(txid: original, satsPerVByte: 4).sendBoost(handOn: handOn)
        XCTAssertEqual(told.withLock { $0 }, [bump.id, "sent"])

        let refused = FakePreparedSend()
        refused.result = .rejected(txid: refused.id, reason: .conflict)
        let failed = FakePreparedSend()
        failed.broadcastError = OnchainWalletError.Connection(reason: "refused")
        wallet.listedTransactions = []
        for (built, end) in [(refused, "refused"), (failed, "not sent")] {
            told.withLock { $0 = [] }
            wallet.onPrepare = { _ in built }
            await assertNotSent { try await self.send.prepareBumpFeeByRbf(txid: self.original, satsPerVByte: 4).sendBoost(handOn: handOn) }
            XCTAssertEqual(told.withLock { $0 }, [built.id, end])
        }

        let unsaved = FakePreparedSend()
        wallet.onPrepare = { _ in unsaved }
        do {
            _ = try await send.prepareBumpFeeByRbf(txid: original, satsPerVByte: 4).sendBoost { _ in throw CocoaError(.fileWriteUnknown) }
            XCTFail("A boost nothing follows was sent")
        } catch {
            XCTAssertTrue(error is CocoaError, "\(error)")
        }
        XCTAssertEqual(unsaved.broadcasts, 0)
        XCTAssertEqual(unsaved.cancels, 1)
    }

    // MARK: - Status

    func testOneTransactionIsThePaymentOnceTheWalletKnowsThatAServerTookIt() async throws {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(original, .accepted, fee: 321)]
        var status = try await send.broadcastStatus(txids: [original])
        XCTAssertEqual(status, .accepted(txid: original, feeSats: 321))

        // Listed without a record: made by ldk-node or on another device, and seen at the server
        wallet.broadcastRecords = []
        wallet.listedTransactions = [FakeOnchainWallet.transaction(original, feeSats: 222)]
        status = try await send.broadcastStatus(txids: [original.uppercased()])
        XCTAssertEqual(status, .accepted(txid: original, feeSats: 222))

        wallet.listedTransactions = [FakeOnchainWallet.transaction(original, confirmed: true, feeSats: 222)]
        wallet.broadcastRecords = [row(original, .unknown)]
        status = try await send.broadcastStatus(txids: [original])
        XCTAssertEqual(status, .accepted(txid: original, feeSats: 222, isConfirmed: true))
    }

    func testOfSeveralTransactionsOnlyAConfirmedOneIsThePayment() async throws {
        // The original is at the server, its replacement has no answer yet
        wallet.listedTransactions = [FakeOnchainWallet.transaction(original), FakeOnchainWallet.transaction(second)]
        wallet.broadcastRecords = [row(original, .accepted), row(second, .unknown, kind: .feeBump, replaces: original)]
        var status = try await send.broadcastStatus(txids: [original, second])
        XCTAssertEqual(status, .unknown)

        wallet.broadcastRecords = [row(original, .accepted), row(second, .dropped)]
        status = try await send.broadcastStatus(txids: [original, second])
        XCTAssertEqual(status, .unknown, "An accepted one of several is not the payment before it confirms")

        wallet.listedTransactions = [FakeOnchainWallet.transaction(second, confirmed: true, feeSats: 700)]
        status = try await send.broadcastStatus(txids: [original, second])
        XCTAssertEqual(status, .accepted(txid: second, feeSats: 700, isConfirmed: true))
    }

    func testAReplacementTheJournalDoesNotKnowCountsAsATransactionOfThePayment() async throws {
        wallet.listedTransactions = [FakeOnchainWallet.transaction(original)]
        wallet.broadcastRecords = [row(original, .accepted), row(second, .unknown, kind: .feeBump, replaces: original, createdAt: 2)]
        var status = try await send.broadcastStatus(txids: [original])
        XCTAssertEqual(status, .unknown, "The original alone would count as accepted")

        wallet.broadcastRecords.append(row(third, .accepted, kind: .feeBump, replaces: second, createdAt: 3))
        wallet.listedTransactions = [FakeOnchainWallet.transaction(third, confirmed: true, feeSats: 900)]
        status = try await send.broadcastStatus(txids: [original])
        XCTAssertEqual(status, .accepted(txid: third, feeSats: 900, isConfirmed: true))
    }

    func testUnknownDroppedAndUnlisted() async throws {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(original, .unknown)]
        var status = try await send.broadcastStatus(txids: [original])
        XCTAssertEqual(status, .unknown)

        wallet.broadcastRecords = [row(original, .dropped), row(second, .dropped)]
        status = try await send.broadcastStatus(txids: [original, second])
        XCTAssertEqual(status, .dropped)

        // One without a record: it may never have been handed over, so nothing is said about the payment
        wallet.broadcastRecords = [row(original, .dropped)]
        status = try await send.broadcastStatus(txids: [original, second])
        XCTAssertEqual(status, .unlisted)

        wallet.broadcastRecords = []
        status = try await send.broadcastStatus(txids: [original])
        XCTAssertEqual(status, .unlisted)
    }

    func testAStatusThatCannotBeReadThrows() async {
        wallet.listBroadcastsError = OnchainWalletError.Internal(reason: "store")
        do {
            _ = try await send.broadcastStatus(txids: [original])
            XCTFail("a status without a read")
        } catch {}
    }

    // MARK: - Rebroadcast

    func testTheEntriesAreReadInLowerCaseWithTheirStateAndKind() async throws {
        wallet.broadcastRecords = [
            row(original.uppercased(), .dropped, kind: .sendAll, fee: 300, createdAt: 7),
            row(second, .unknown, kind: .feeBump, replaces: original.uppercased(), fee: 600, createdAt: 8),
            row(third, .accepted, kind: .cpfp, createdAt: 9),
        ]
        let entries = try await send.pendingBroadcasts()
        XCTAssertEqual(entries, [
            OnchainBroadcastEntry(txid: original, state: .dropped, kind: .sendAll, feeSats: 300, createdAt: 7),
            OnchainBroadcastEntry(txid: second, state: .unknown, kind: .feeBump, feeSats: 600, replacesTxid: original, createdAt: 8),
            OnchainBroadcastEntry(txid: third, state: .accepted, kind: .cpfp, feeSats: 500, createdAt: 9),
        ])
    }

    func testEachAnswerOfARebroadcastReachesTheCallerAndASyncFollows() async throws {
        let answers: [(OnchainRebroadcastResult, OnchainRebroadcastOutcome)] = [
            (.accepted(txid: original), .accepted),
            (.unknown(txid: original), .unknown),
            (.refused(txid: original, reason: .missingInputs), .refused(reason: "missingInputs")),
        ]
        for (index, (answer, expected)) in answers.enumerated() {
            wallet.onRebroadcast = { _ in answer }
            let outcome = try await send.rebroadcast(txid: original)
            XCTAssertEqual(outcome, expected)
            XCTAssertEqual(syncs.all.count, index + 1, "\(expected)")
        }
        XCTAssertEqual(wallet.rebroadcasts, [original, original, original])
        XCTAssertTrue(wallet.prepares.isEmpty)
    }

    func testAnErrorOfARebroadcastReachesTheCallerUnchanged() async {
        let errors: [OnchainWalletError] = [
            .TransactionNotFound, .TransactionAlreadyConfirmed, .InputsAlreadySpent, .ParentTransactionDropped(parentTxid: parent),
            .Connection(reason: "refused"),
        ]
        for (index, error) in errors.enumerated() {
            wallet.onRebroadcast = { _ in throw error }
            do {
                let outcome = try await send.rebroadcast(txid: original)
                XCTFail("\(outcome)")
            } catch let thrown as OnchainWalletError {
                XCTAssertEqual(thrown, error)
            } catch {
                XCTFail("\(error)")
            }
            XCTAssertEqual(syncs.all.count, index + 1, "\(error)")
        }
    }

    // MARK: - Retry

    func testARetryRaisesTheNewestTransactionTheWalletTracks() async throws {
        wallet.listedTransactions = [FakeOnchainWallet.transaction(original)]
        wallet.broadcastRecords = [row(second, .dropped)]
        _ = try await send.prepareRetry(attempt(candidates: [original, second, third]), satsPerVByte: 6, deadline: nil)
        XCTAssertEqual(wallet.prepares, ["bump \(second) @1500"], "the third has neither a record nor a listing")
    }

    func testARetryOfADroppedPaymentAtItsOwnRateHandsTheSameTransactionOverAgain() async throws {
        for isMaxAmount in [false, true] {
            wallet.listedTransactions = []
            wallet.broadcastRecords = [row(original, .dropped, kind: isMaxAmount ? .sendAll : .send, fee: 500)]
            let retry = try await send.prepareRetry(attempt(isMaxAmount: isMaxAmount), satsPerVByte: 2, deadline: nil)
            XCTAssertEqual(retry.txid, original)
            XCTAssertEqual(retry.inputs, [coin])
            XCTAssertEqual(retry.recipientAmountSats, 1234)
            XCTAssertEqual(retry.miningFeeSats, 500)
            await retry.release()
            XCTAssertEqual(wallet.broadcastRecords.first?.state, .dropped, "releasing it changes nothing")

            let outcome = try await retry.broadcast()
            let again = try await retry.broadcast()
            XCTAssertEqual(outcome, .accepted(txid: original))
            XCTAssertEqual(again, outcome)
        }
        XCTAssertEqual(wallet.rebroadcasts, [original, original], "once for each payment")
        XCTAssertEqual(syncs.all.count, 2)
        XCTAssertTrue(wallet.prepares.isEmpty)
    }

    func testTheRateOfTheNewestTrackedVersionDecidesHowADroppedPaymentIsRetried() async throws {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(original, .dropped), row(second, .dropped, kind: .feeBump, replaces: original, fee: 1500, createdAt: 2)]
        let attempt = attempt(candidates: [original, second], rates: [2, 6], fees: [500, 1500])

        let same = try await send.prepareRetry(attempt, satsPerVByte: 6, deadline: nil)
        XCTAssertEqual(same.txid, second)
        XCTAssertEqual(same.miningFeeSats, 1500)
        XCTAssertTrue(wallet.prepares.isEmpty)

        do {
            _ = try await send.prepareRetry(attempt, satsPerVByte: 5, deadline: nil)
            XCTFail("a lower rate was taken")
        } catch let OnchainSendAttemptError.retryFeeTooLow(minimum) {
            XCTAssertEqual(minimum, 6)
        }
        XCTAssertTrue(wallet.prepares.isEmpty)

        _ = try await send.prepareRetry(attempt, satsPerVByte: 7, deadline: nil)
        XCTAssertEqual(wallet.prepares, ["bump \(second) @1750"])
        XCTAssertTrue(wallet.rebroadcasts.isEmpty)
    }

    func testOnlyADroppedPaymentWithAKnownRateIsHandedOverAgain() async throws {
        wallet.listedTransactions = []
        for state in [OnchainBroadcastState.unknown, .accepted] {
            wallet.broadcastRecords = [row(original, state)]
            _ = try await send.prepareRetry(attempt(), satsPerVByte: 2, deadline: nil)
        }
        // A replacement the journal did not get to store: its rate is not known
        wallet.broadcastRecords = [row(original, .dropped), row(second, .dropped, kind: .feeBump, replaces: original, createdAt: 2)]
        _ = try await send.prepareRetry(attempt(), satsPerVByte: 2, deadline: nil)
        XCTAssertEqual(wallet.prepares, ["bump \(original) @500", "bump \(original) @500", "bump \(second) @500"])
        XCTAssertTrue(wallet.rebroadcasts.isEmpty)
    }

    private func droppedRetry(deadline: PaykitPreciseInstant? = nil) async throws -> Bitkit.PreparedOnchainSend {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(original, .dropped)]
        return try await send.prepareRetry(attempt(), satsPerVByte: 2, deadline: deadline)
    }

    func testARefusedRetryOfADroppedPaymentDoesNotSayThatNothingWasSent() async throws {
        let retry = try await droppedRetry()
        wallet.onRebroadcast = { .refused(txid: $0, reason: .feeTooLow) }
        do {
            let outcome = try await retry.broadcast()
            XCTFail("\(outcome)")
        } catch let OnchainSendAttemptError.retryRefused(reason) {
            XCTAssertEqual(reason, "feeTooLow")
        }
    }

    func testAnErrorBeforeADroppedPaymentIsHandedOverLeavesItAsItWas() async throws {
        let retry = try await droppedRetry()
        wallet.onRebroadcast = { _ in throw OnchainWalletError.Connection(reason: "refused") }
        await assertNotSent({ try await retry.broadcast() }) {
            XCTAssertEqual($0 as? OnchainWalletError, .Connection(reason: "refused"))
        }
    }

    func testAnErrorAfterADroppedPaymentWasMarkedAsHandedOverIsNotKnown() async throws {
        let retry = try await droppedRetry()
        let records = [row(original, .unknown)]
        wallet.onRebroadcast = { [wallet] _ in
            wallet?.broadcastRecords = records
            throw OnchainWalletError.Internal(reason: "store")
        }
        await assertNotKnown { try await retry.broadcast() }

        let closing = try await droppedRetry()
        wallet.onRebroadcast = { [open] _ in
            open?.value = false
            throw OnchainWalletError.Internal(reason: "store")
        }
        await assertNotKnown { try await closing.broadcast() }
    }

    func testADroppedPaymentIsNotHandedOverWhenThingsChangedDuringTheApproval() async throws {
        let foundAgain = try await droppedRetry()
        wallet.broadcastRecords = [row(original, .unknown)]
        await assertNotSent { try await foundAgain.broadcast() }
        XCTAssertEqual(syncs.all.count, 1, "the sync that settles the attempt")

        let late = try await droppedRetry(deadline: PaykitPreciseInstant(date: Date().addingTimeInterval(0.2)))
        try await Task.sleep(for: .milliseconds(400))
        await assertNotSent { try await late.broadcast() }

        let closed = try await droppedRetry()
        open.value = false
        await assertNotSent { try await closed.broadcast() }
        XCTAssertTrue(wallet.rebroadcasts.isEmpty)
    }

    func testARetryOfAnUntrackedPaymentSpendsTheSameCoinsToTheSameAddress() async throws {
        wallet.listedTransactions = []
        _ = try await send.prepareRetry(attempt(candidates: [original, second]), satsPerVByte: 6, deadline: nil)
        XCTAssertEqual(wallet.prepares, ["send \(address) 1234 @1500 [\(parent):0]"])
    }

    // MARK: - Retry of a payment of everything

    /// One transaction that spends both coins and leaves no change.
    private func attemptOfEverything(isAmountFixed: Bool = false) -> OnchainSendAttempt {
        var attempt = attemptWithSmallerVersion()
        attempt.isAmountFixed = isAmountFixed
        attempt.txid = original
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [coin, otherCoin], satsPerVbyte: 2, paymentIdentity: nil, candidateTxids: [original],
            candidateFeeRates: [original: 2], candidateFeeSats: [original: 500],
            candidateAmounts: [original: 1234], candidateInputs: [original: [coin, otherCoin]]
        )
        return attempt
    }

    /// Everything of the coins, for a wallet that has nothing left for a higher fee.
    private func onlyEverything(_ amount: UInt64, _ coins: [OnchainOutpoint]) -> FakePreparedSend {
        let smaller = FakePreparedSend()
        smaller.amount = amount
        smaller.coins = coins.map(\.core)
        wallet.onPrepare = {
            guard $0.hasPrefix("sendAll") else { throw OnchainWalletError.NoChangeOutput }
            return smaller
        }
        return smaller
    }

    private func assertRetry(
        _ attempt: OnchainSendAttempt, fails expected: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await send.prepareRetry(attempt, satsPerVByte: 7, deadline: nil)
            XCTFail("built a retry", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? OnchainSendAttemptError)?.retryRefusal?.key, expected, "\(error)", file: file, line: line)
        }
    }

    func testAHigherFeeOfADroppedPaymentOfEverythingComesFromItsAmount() async throws {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(original, .dropped, kind: .sendAll)]
        for coins in [[coin, otherCoin], [coin]] {
            let built = onlyEverything(1000, coins)
            let retry = try await send.prepareRetry(attemptOfEverything(), satsPerVByte: 7, deadline: nil)
            XCTAssertEqual(retry.recipientAmountSats, 1000)
            XCTAssertEqual(retry.inputs, coins)
            XCTAssertEqual(built.cancels, 0)
        }
        XCTAssertEqual(wallet.prepares.count, 4)
        XCTAssertEqual(wallet.prepares.last?.hasPrefix("sendAll \(address) @1750 [\(parent):0"), true)
        XCTAssertEqual(wallet.prepares.last?.contains(otherCoin.txid), true)
    }

    func testAPaymentWithAFixedAmountNeverGetsSmaller() async {
        wallet.listedTransactions = []
        for state in [OnchainBroadcastState.dropped, .unknown] {
            wallet.broadcastRecords = [row(original, state, kind: .sendAll)]
            _ = onlyEverything(1000, [coin])
            await assertRetry(attemptOfEverything(isAmountFixed: true), fails: "wallet__send_retry_amount_fixed")
        }
        XCTAssertEqual(wallet.prepares, ["bump \(original) @1750", "bump \(original) @1750"])
    }

    func testAPaymentThatMayBeOnTheNetworkDoesNotGetSmaller() async {
        _ = onlyEverything(1000, [coin])
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(original, .unknown, kind: .sendAll)]
        await assertRetry(attemptOfEverything(), fails: "wallet__send_retry_checking")
        wallet.broadcastRecords = []
        wallet.listedTransactions = [FakeOnchainWallet.transaction(original)]
        await assertRetry(attemptOfEverything(), fails: "wallet__send_retry_checking")
        XCTAssertEqual(wallet.prepares, ["bump \(original) @1750", "bump \(original) @1750"])
    }

    func testASmallerPaymentSpendsOnlyItsCoinsConflictsWithEveryVersionAndPaysLess() async {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(second, .dropped, kind: .sendAll)]
        let stranger = OnchainOutpoint(txid: third, vout: 0)
        // The newest version pays 1000 and spends only the first coin
        let wrong: [(UInt64, [OnchainOutpoint])] = [
            (900, [otherCoin]), (900, [coin, stranger]), (1000, [coin]), (1100, [coin, otherCoin]),
        ]
        for (amount, coins) in wrong {
            let built = onlyEverything(amount, coins)
            do {
                _ = try await send.prepareRetry(attemptWithSmallerVersion(), satsPerVByte: 7, deadline: nil)
                XCTFail("built \(amount) from \(coins)")
            } catch {
                XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, .coinsNotWorthFee, "\(error)")
            }
            XCTAssertEqual(built.cancels, 1)
        }
    }

    func testAnotherErrorOfAPaymentOfEverythingMakesNoSmallerOne() async {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(original, .dropped, kind: .sendAll)]
        wallet.onPrepare = { _ in throw OnchainWalletError.UneconomicalOutputs }
        do {
            _ = try await send.prepareRetry(attemptOfEverything(), satsPerVByte: 7, deadline: nil)
            XCTFail("built a retry")
        } catch {}
        XCTAssertEqual(wallet.prepares.count, 1)
    }

    func testAnUntrackedPaymentIsBuiltAgainWithTheAmountOfItsNewestVersion() async throws {
        wallet.listedTransactions = []
        let both = FakePreparedSend()
        both.coins = [coin.core, otherCoin.core]
        wallet.onPrepare = { _ in both }
        _ = try await send.prepareRetry(attemptWithSmallerVersion(), satsPerVByte: 7, deadline: nil)
        // The version the wallet still tracks pays more than the newest one
        wallet.broadcastRecords = [row(original, .dropped, kind: .sendAll)]
        _ = try await send.prepareRetry(attemptWithSmallerVersion(), satsPerVByte: 7, deadline: nil)
        XCTAssertEqual(wallet.prepares.count, 2)
        for built in wallet.prepares {
            XCTAssertTrue(built.hasPrefix("send \(address) 1000 @1750 [\(parent):0"), built)
            XCTAssertTrue(built.contains(otherCoin.txid), built)
        }
    }

    func testADroppedVersionIsSentAgainWithItsOwnAmountAndCoins() async throws {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(second, .dropped, kind: .sendAll)]
        let newest = try await send.prepareRetry(attemptWithSmallerVersion(), satsPerVByte: 5, deadline: nil)
        XCTAssertEqual(newest.recipientAmountSats, 1000)
        XCTAssertEqual(newest.inputs, [coin])
        wallet.broadcastRecords = [row(original, .dropped, kind: .sendAll)]
        let first = try await send.prepareRetry(attemptWithSmallerVersion(), satsPerVByte: 2, deadline: nil)
        XCTAssertEqual(first.recipientAmountSats, 1234)
        XCTAssertEqual(Set(first.inputs), [coin, otherCoin])
        XCTAssertTrue(wallet.prepares.isEmpty)
    }

    func testAnUnknownAmountIsReadFromTheWalletAndIsNeverGuessed() async throws {
        var attempt = attemptWithSmallerVersion()
        attempt.recoveryContext?.candidateAmounts = [original: 1234]
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(second, .dropped, kind: .sendAll)]
        do {
            _ = try await send.prepareRetry(attempt, satsPerVByte: 5, deadline: nil)
            XCTFail("sent again without its amount")
        } catch {
            XCTAssertEqual((error as? OnchainSendAttemptError)?.retryRefusal?.key, "wallet__send_retry_checking")
        }
        _ = onlyEverything(900, [coin])
        await assertRetry(attempt, fails: "wallet__send_retry_checking")

        store(second, spends: [coin], outputs: [(address, 1000)])
        let same = try await send.prepareRetry(attempt, satsPerVByte: 5, deadline: nil)
        XCTAssertEqual(same.recipientAmountSats, 1000)
        let smaller = try await send.prepareRetry(attempt, satsPerVByte: 7, deadline: nil)
        XCTAssertEqual(smaller.recipientAmountSats, 900)
    }

    func testARetryThatSharesNoCoinWithAVersionIsRefusedAndFreed() async {
        wallet.listedTransactions = []
        wallet.broadcastRecords = [row(second, .dropped, kind: .sendAll)]
        let built = FakePreparedSend()
        built.coins = [otherCoin.core]
        wallet.onPrepare = { _ in built }
        do {
            _ = try await send.prepareRetry(attemptWithSmallerVersion(), satsPerVByte: 7, deadline: nil)
            XCTFail("built a retry that can confirm beside a version")
        } catch OnchainSendAttemptError.retryConstruction {} catch { XCTFail("\(error)") }
        XCTAssertEqual(built.cancels, 1)
    }

    func testARetryPastItsDeadlineBuildsNothing() async {
        wallet.listedTransactions = []
        do {
            _ = try await send.prepareRetry(attempt(), satsPerVByte: 6, deadline: PaykitPreciseInstant(date: Date().addingTimeInterval(-1)))
            XCTFail("built a retry after the deadline")
        } catch {}
        XCTAssertTrue(wallet.prepares.isEmpty)
    }

    // MARK: - Cancel

    func testACancelSpendsOnlyTheOriginalCoinsToAnOwnAddressAndPaysMoreThanEveryCandidate() async throws {
        let release = FakePreparedSend()
        release.coins = [coin.core]
        release.fee = 701
        wallet.onPrepare = { _ in release }
        let prepared = try await send.prepareCancel(attempt(candidates: [original, second], rates: [2, 5], fees: [500, 700]))
        XCTAssertEqual(wallet.prepares, ["sendAll bcrt1qown @1750 [\(parent):0]"])
        XCTAssertEqual(prepared.miningFeeSats, 701)
        XCTAssertEqual(release.cancels, 0)
    }

    func testACancelThatDoesNotOutbidIsBuiltAgainAtAHigherRateAndTheFirstIsFreed() async throws {
        let low = FakePreparedSend()
        low.coins = [coin.core]
        low.fee = 600
        let high = FakePreparedSend()
        high.coins = [coin.core]
        high.fee = 800
        var built = [low, high]
        wallet.onPrepare = { _ in built.removeFirst() }
        let prepared = try await send.prepareCancel(attempt(candidates: [original, second], rates: [2, 5], fees: [500, 700]))
        // 701 sats at the size 600 sats buys at 1750 sat/kwu: 701 * 1750 / 600 + 1
        XCTAssertEqual(wallet.prepares, ["sendAll bcrt1qown @1750 [\(parent):0]", "sendAll bcrt1qown @2045 [\(parent):0]"])
        XCTAssertEqual(prepared.miningFeeSats, 800)
        XCTAssertEqual(low.cancels, 1)
        XCTAssertEqual(high.cancels, 0)
    }

    func testACancelWhoseCoinsCostTooMuchIsTriedOnceAtTheLowestRateThatReplaces() async throws {
        let release = FakePreparedSend()
        release.coins = [coin.core]
        release.fee = 701
        var calls = 0
        wallet.onPrepare = { _ in
            calls += 1
            if calls == 1 {
                throw OnchainWalletError.UneconomicalOutputs
            }
            return release
        }
        _ = try await send.prepareCancel(attempt(candidates: [original, second], rates: [2, 5], fees: [500, 700]))
        XCTAssertEqual(wallet.prepares, ["sendAll bcrt1qown @1750 [\(parent):0]", "sendAll bcrt1qown @1500 [\(parent):0]"])
    }

    func testACancelThatIsRefusedTwiceForItsCoinsLeavesTheAttemptWaiting() async {
        wallet.onPrepare = { _ in throw OnchainWalletError.UneconomicalOutputs }
        do {
            _ = try await send.prepareCancel(attempt(candidates: [original, second], rates: [2, 5], fees: [500, 700]))
            XCTFail("built a cancel")
        } catch {
            XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, .coinsNotWorthFee)
        }
        XCTAssertEqual(wallet.prepares.count, 2)
    }

    /// A wallet that builds a cancel only at `floor` sat/kwu or above and names that rate below it, as bitkit-core
    /// does for coins that a transaction it handed out earlier spends too.
    private func refuseBelow(_ floor: UInt64, fee: UInt64 = 900) -> FakePreparedSend {
        let release = FakePreparedSend()
        release.coins = [coin.core]
        release.fee = fee
        wallet.onPrepare = { label in
            guard Self.rate(label) >= floor else { throw OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: floor) }
            return release
        }
        return release
    }

    private static func rate(_ label: String) -> UInt64 {
        label.split(separator: " ").first { $0.hasPrefix("@") }.flatMap { UInt64($0.dropFirst()) } ?? 0
    }

    func testACancelOfADroppedPaymentIsBuiltAgainAtTheRateTheWalletNames() async throws {
        // The payment's transaction was dropped; bitkit-core still counts it as a rival of the cancel. Its fee, 700,
        // is below the cancel's by the journal's measure, and the wallet still asks for more.
        wallet.broadcastRecords = [row(original, .dropped), row(second, .dropped, kind: .feeBump, replaces: original, fee: 700)]
        let release = refuseBelow(3001)
        let prepared = try await send.prepareCancel(attempt(candidates: [original, second], rates: [2, 5], fees: [500, 700]))
        // The named rate is asked as it is: 3001 sat/kwu, not 13 sat/vB
        XCTAssertEqual(wallet.prepares, ["sendAll bcrt1qown @1750 [\(parent):0]", "sendAll bcrt1qown @3001 [\(parent):0]"])
        XCTAssertEqual(prepared.miningFeeSats, 900)
        XCTAssertEqual(release.cancels, 0)
    }

    func testACancelAfterADroppedFirstCancelFollowsEveryRateTheWalletNames() async throws {
        // The first cancel was handed over and dropped. The journal does not count it among the payment's
        // transactions, so only the wallet can say what the next one has to pay; it names a rate twice.
        var releasing = attempt(candidates: [original], rates: [2], fees: [500])
        releasing.releaseApproved = true
        releasing.releaseTxid = third
        wallet.broadcastRecords = [row(original, .dropped), row(third, .dropped, kind: .sendAll, fee: 2000)]
        let release = FakePreparedSend()
        release.coins = [coin.core]
        release.fee = 2100
        wallet.onPrepare = { label in
            switch Self.rate(label) {
            case ..<2000: throw OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 2000)
            case ..<2600: throw OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 2600)
            default: return release
            }
        }
        let prepared = try await send.prepareCancel(releasing)
        XCTAssertEqual(wallet.prepares.map(Self.rate), [1000, 2000, 2600])
        XCTAssertEqual(prepared.txid, release.id)
    }

    func testACancelWhoseNamedRateCostsMoreThanTheCoinsHoldEndsWithThatError() async {
        // Too low at the first rate, not worth the fee at the named one: there is no rate between
        wallet.onPrepare = { label in
            if Self.rate(label) < 3000 {
                throw OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 3000)
            }
            throw OnchainWalletError.UneconomicalOutputs
        }
        do {
            _ = try await send.prepareCancel(attempt())
            XCTFail("built a cancel")
        } catch {
            XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, .coinsNotWorthFee, "\(error)")
        }
        XCTAssertEqual(wallet.prepares.map(Self.rate), [1000, 3000])
    }

    func testACancelNeverGoesBackAndForthBetweenTheTwoRefusals() async {
        // Not worth the fee at the first rate, too low at the lowest: the named rate is the one already refused
        wallet.onPrepare = { label in
            if Self.rate(label) >= 1000 {
                throw OnchainWalletError.UneconomicalOutputs
            }
            throw OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 1000)
        }
        do {
            _ = try await send.prepareCancel(attempt())
            XCTFail("built a cancel")
        } catch {
            XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, .coinsNotWorthFee, "\(error)")
        }
        XCTAssertEqual(wallet.prepares.map(Self.rate), [1000, 750], "Two builds, then the error of the coins")
    }

    func testACancelGivesUpAfterABoundedNumberOfNamedRates() async {
        wallet.onPrepare = { label in throw OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: Self.rate(label) + 10) }
        do {
            _ = try await send.prepareCancel(attempt())
            XCTFail("built a cancel")
        } catch {
            guard case OnchainSendAttemptError.retryConstruction = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(wallet.prepares.count, OnchainCoreSend.cancelRounds)
    }

    func testANamedRateThatIsNotAboveTheAskedOneIsNotFollowed() async {
        wallet.onPrepare = { label in throw OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: Self.rate(label)) }
        do {
            _ = try await send.prepareCancel(attempt())
            XCTFail("built a cancel")
        } catch {
            XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, .replacementFeeTooLow(minSatsPerVByte: 4, minSatPerKwu: 1000))
        }
        XCTAssertEqual(wallet.prepares.count, 1)
    }

    func testTheNamedRateIsCarriedInBothUnits() {
        let reason = Bitkit.OnchainError.of(OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 3001))
        XCTAssertEqual(reason?.kind, .replacementFeeTooLow(minSatsPerVByte: 13, minSatPerKwu: 3001))
    }

    func testACancelThatSpendsNoOriginalCoinIsRefusedAndFreed() async {
        let release = FakePreparedSend()
        release.coins = [OnchainOutPoint(txid: third, vout: 0)]
        release.fee = 10000
        wallet.onPrepare = { _ in release }
        do {
            _ = try await send.prepareCancel(attempt())
            XCTFail("accepted a release of other coins")
        } catch {
            guard case OnchainSendAttemptError.retryConstruction = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(release.cancels, wallet.prepares.count)
    }

    private var otherCoin: OnchainOutpoint {
        OnchainOutpoint(txid: parent, vout: 1)
    }

    /// A payment of `coin` and `otherCoin` whose second version spends only `coin`.
    private func attemptWithSmallerVersion() -> OnchainSendAttempt {
        var attempt = attempt(candidates: [original, second], rates: [2, 5], fees: [500, 700], isMaxAmount: true)
        attempt.isAmountFixed = false
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [coin, otherCoin], satsPerVbyte: 2, paymentIdentity: nil, candidateTxids: [original, second],
            candidateFeeRates: [original: 2, second: 5], candidateFeeSats: [original: 500, second: 700],
            candidateAmounts: [original: 1234, second: 1000], candidateInputs: [original: [coin, otherCoin], second: [coin]]
        )
        return attempt
    }

    private func assertCancelRefused(_ attempt: OnchainSendAttempt, _ message: String = "", file: StaticString = #filePath,
                                     line: UInt = #line) async
    {
        do {
            _ = try await send.prepareCancel(attempt)
            XCTFail("built a cancel: \(message)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OnchainSendAbandonError, .mayStillConfirm, "\(error) \(message)", file: file, line: line)
        }
    }

    func testACancelThatLeavesOutTheCoinAVersionSpendsIsRefusedAndFreed() async throws {
        let release = FakePreparedSend()
        release.coins = [otherCoin.core]
        release.fee = 900
        wallet.onPrepare = { _ in release }
        await assertCancelRefused(attemptWithSmallerVersion())
        XCTAssertEqual(release.cancels, 1)
        XCTAssertEqual(wallet.prepares.count, 1, "A higher rate only leaves out more coins")

        // The one that shares it is enough, also without the other coin
        let sharing = FakePreparedSend()
        sharing.coins = [coin.core]
        sharing.fee = 900
        wallet.onPrepare = { _ in sharing }
        let prepared = try await send.prepareCancel(attemptWithSmallerVersion())
        XCTAssertTrue(OnchainSendAttemptService.releaseOutbids(prepared, attemptWithSmallerVersion()))
        XCTAssertEqual(sharing.cancels, 0)
    }

    func testACancelIsRefusedWhenNothingTellsWhatAVersionSpends() async throws {
        var unknown = attemptWithSmallerVersion()
        unknown.recoveryContext?.candidateInputs?[second] = nil
        await assertCancelRefused(unknown, "a version of the journal")
        XCTAssertTrue(wallet.prepares.isEmpty)

        // The wallet's own record of it is enough
        store(second, spends: [coin], outputs: [])
        let release = FakePreparedSend()
        release.coins = [coin.core, otherCoin.core]
        release.fee = 900
        wallet.onPrepare = { _ in release }
        _ = try await send.prepareCancel(unknown)

        // A replacement the journal did not get to store
        wallet.broadcastRecords = [row(second, .dropped), row(third, .dropped, kind: .feeBump, replaces: second)]
        await assertCancelRefused(unknown, "a version only bitkit-core knows")

        // The journal and the wallet differ
        wallet.broadcastRecords = []
        store(second, spends: [otherCoin], outputs: [])
        await assertCancelRefused(attemptWithSmallerVersion(), "two answers")
    }

    func testACancelAfterARestoreSpendsEveryOriginalCoin() async throws {
        var restored = attemptWithSmallerVersion()
        restored.restoredFromBackup = true
        let release = FakePreparedSend()
        release.coins = [coin.core]
        release.fee = 900
        wallet.onPrepare = { _ in release }
        await assertCancelRefused(restored)
        release.coins = [coin.core, otherCoin.core]
        let prepared = try await send.prepareCancel(restored)
        XCTAssertTrue(OnchainSendAttemptService.releaseOutbids(prepared, restored))
        XCTAssertFalse(OnchainSendAttemptService.releaseOutbids(
            Bitkit.PreparedOnchainSend(
                txid: prepared.txid, inputs: [coin], recipientAmountSats: 1, miningFeeSats: 900, broadcast: { .unknown(txid: "") }
            ), restored
        ), "The journal checks it again")
    }

    func testACancelPaysMoreThanAVersionOnlyTheWalletKnows() async throws {
        wallet.broadcastRecords = [row(second, .dropped), row(third, .dropped, kind: .feeBump, replaces: second, fee: 1500)]
        store(third, spends: [coin], outputs: [])
        let fees: [UInt64] = [1500, 1501]
        var built: [FakePreparedSend] = []
        wallet.onPrepare = { [coin] _ in
            let release = FakePreparedSend()
            release.coins = [coin.core]
            release.fee = fees[min(built.count, 1)]
            built.append(release)
            return release
        }
        let prepared = try await send.prepareCancel(attemptWithSmallerVersion())
        XCTAssertEqual(prepared.miningFeeSats, 1501)
        XCTAssertEqual(built.first?.cancels, 1)
    }

    func testCancelIsAllowedForEveryMixOfDroppedAndUntrackedTransactions() async throws {
        let parents = [FakeOnchainWallet.transaction(parent, confirmed: true)]
        let cases: [(rows: [OnchainPendingBroadcast], listed: [OnchainWalletTransaction], allowed: Bool)] = [
            ([row(original, .dropped), row(second, .dropped)], [], true),
            ([row(original, .dropped)], parents, true),
            ([], parents, true),
            // An untracked one needs the transactions its coins came from in the wallet's view
            ([], [], false),
            ([row(original, .dropped)], [], false),
            ([row(original, .unknown), row(second, .dropped)], parents, false),
            ([row(original, .accepted), row(second, .dropped)], parents, false),
            ([row(original, .dropped)], parents + [FakeOnchainWallet.transaction(second)], false),
            // A replacement the journal does not know still stands in the way
            ([row(original, .dropped), row(second, .dropped), row(third, .unknown, kind: .feeBump, replaces: second)], parents, false),
        ]
        for (index, testCase) in cases.enumerated() {
            wallet.broadcastRecords = testCase.rows
            wallet.listedTransactions = testCase.listed
            let allowed = try await send.candidatesNeverReachedNetwork(attempt(candidates: [original, second]))
            XCTAssertEqual(allowed, testCase.allowed, "case \(index)")
        }
    }

    func testCancelIsNotJudgedWhenTheWalletClosesDuringEitherRead() async throws {
        for closesDuring in FakeOnchainWallet.ListRead.allCases {
            open.value = true
            wallet.broadcastRecords = []
            wallet.listedTransactions = [FakeOnchainWallet.transaction(parent, confirmed: true)]
            wallet.onListRead = {
                [open] in if $0 == closesDuring {
                    open?.value = false
                }
            }
            do {
                let allowed = try await send.candidatesNeverReachedNetwork(attempt())
                XCTFail("\(closesDuring): judged as \(allowed)")
            } catch {
                XCTAssertTrue(error is OnchainWalletNotOpen, "\(closesDuring): \(error)")
            }
        }
    }

    // MARK: - A coin that another transaction spent

    private func store(_ txid: String, spends: [OnchainOutpoint], outputs: [(String?, Int64)]) {
        details[txid] = BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: txid, amountSats: 0,
            inputs: spends.map { TxInput(txid: $0.txid, vout: $0.vout, scriptsig: "", witness: [], sequence: 0) },
            outputs: outputs.enumerated().map {
                TxOutput(scriptpubkey: "", scriptpubkeyType: nil, scriptpubkeyAddress: $1.0, value: $1.1, n: UInt32($0))
            }
        )
    }

    func testAConfirmedSpenderIsNamedWithItsOutputs() async throws {
        wallet.spendableCoins = []
        wallet.listedTransactions = [FakeOnchainWallet.transaction(third, confirmed: true, feeSats: 410)]
        store(third, spends: [coin], outputs: [(address, 900), ("bcrt1qchange", 100), (address, 50)])
        let spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertEqual(spender?.txid, third)
        XCTAssertEqual(spender?.feeSats, 410)
        XCTAssertEqual(spender?.paidSats(to: address), 950)
        XCTAssertNil(spender?.paidSats(to: "bcrt1qother"))
    }

    func testNoSpenderIsNamedWithoutAConfirmedTransactionWhoseDetailsCanBeRead() async throws {
        wallet.spendableCoins = []
        // Unconfirmed
        wallet.listedTransactions = [FakeOnchainWallet.transaction(third)]
        store(third, spends: [coin], outputs: [(address, 900)])
        var spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)

        // One of the payment's own transactions
        wallet.listedTransactions = [FakeOnchainWallet.transaction(original, confirmed: true)]
        store(original, spends: [coin], outputs: [(address, 900)])
        spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)

        // Confirmed, and no details were stored
        wallet.listedTransactions = [FakeOnchainWallet.transaction(third, confirmed: true)]
        details = [:]
        spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)

        // Confirmed, spends another coin
        store(third, spends: [OnchainOutpoint(txid: parent, vout: 7)], outputs: [(address, 900)])
        spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)

        // Outputs that cannot be read
        store(third, spends: [coin], outputs: [(address, -1)])
        spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)
        store(third, spends: [coin], outputs: [])
        spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)
    }

    func testACoinThatIsOnlyMissingFromTheSpendableCoinsNamesNoSpender() async throws {
        // Held by a prepared send, or its parent is unconfirmed again
        wallet.spendableCoins = []
        wallet.listedTransactions = [FakeOnchainWallet.transaction(parent, confirmed: true)]
        store(parent, spends: [OnchainOutpoint(txid: third, vout: 0)], outputs: [("bcrt1qmine", 5000)])
        let spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)
    }

    func testATransactionBelowTheBlockOfTheCoinsOwnTransactionIsNotRead() async throws {
        wallet.spendableCoins = []
        // The coin's transaction is in block 500: nothing in an earlier block can spend the coin
        wallet.listedTransactions = [
            FakeOnchainWallet.transaction(parent, confirmed: true, height: 500),
            FakeOnchainWallet.transaction(second, confirmed: true, height: 499),
            FakeOnchainWallet.transaction(third, confirmed: true, height: 500),
        ]
        store(second, spends: [coin], outputs: [(address, 900)])
        store(third, spends: [OnchainOutpoint(txid: parent, vout: 9)], outputs: [(address, 900)])
        let spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)
        XCTAssertEqual(Set(reads.children), [parent, third], "The one below the coin's block was not read")
    }

    // MARK: - A cancel with the coins that are left

    /// Two versions that both spend the coin that is left, which is the second of the two. Neither has an entry.
    private func attemptWithACoinMissing() -> OnchainSendAttempt {
        var attempt = attemptWithSmallerVersion()
        attempt.recoveryContext?.candidateInputs?[second] = [otherCoin]
        wallet.spendableCoins = [FakeOnchainWallet.coin(parent)]
        wallet.broadcastRecords = []
        wallet.listedTransactions = []
        return attempt
    }

    func testTheCoinsThatAreLeftCanCancelWhenEachVersionSpendsOneOfThem() async throws {
        let missing = try await send.missingCoins(attemptWithACoinMissing())
        XCTAssertEqual(missing, [coin])
    }

    func testTheCoinsThatAreLeftCannotCancelInAnyOtherCase() async throws {
        let stranger = String(repeating: "d4", count: 32)
        let cases: [(name: String, change: (inout OnchainSendAttempt) -> Void)] = [
            ("no coin is missing", { [self] _ in
                wallet.spendableCoins = [FakeOnchainWallet.coin(parent), FakeOnchainWallet.coin(parent, vout: 0)]
            }),
            ("no coin is left", { [self] _ in wallet.spendableCoins = [] }),
            ("a version has an entry", { [self] _ in wallet.broadcastRecords = [row(original, .dropped)] }),
            ("a version is listed", { [self] _ in wallet.listedTransactions = [FakeOnchainWallet.transaction(second)] }),
            ("a replacement the journal does not know has an entry", { [self] _ in
                wallet.broadcastRecords = [row(third, .dropped, replaces: second)]
            }),
            ("a version spends only the missing coin", { [self] in $0.recoveryContext?.candidateInputs?[second] = [coin] }),
            ("the coins of a version are not known", { [self] in $0.recoveryContext?.candidateInputs?[second] = nil }),
            ("a pending payment of this wallet spends the coin", { [self] _ in
                wallet.broadcastRecords = [row(stranger, .unknown)]
                store(stranger, spends: [coin], outputs: [(address, 900)])
            }),
            ("a pending payment cannot be read", { [self] _ in wallet.listedTransactions = [FakeOnchainWallet.transaction(stranger)] }),
        ]
        for (name, change) in cases {
            details = [:]
            var attempt = attemptWithACoinMissing()
            change(&attempt)
            let missing = try await send.missingCoins(attempt)
            XCTAssertNil(missing, name)
        }
        // A pending payment with other coins is in nobody's way
        let attempt = attemptWithACoinMissing()
        wallet.listedTransactions = [FakeOnchainWallet.transaction(stranger)]
        store(stranger, spends: [OnchainOutpoint(txid: third, vout: 0)], outputs: [(address, 900)])
        let missing = try await send.missingCoins(attempt)
        XCTAssertEqual(missing, [coin])
    }

    func testACancelWithRemainingCoinsNamesOnlyThose() async throws {
        let attempt = attemptWithACoinMissing()
        let release = FakePreparedSend()
        release.coins = [otherCoin.core]
        release.fee = 900
        wallet.onPrepare = { _ in release }
        let prepared = try await send.prepareCancel(attempt, onlyRemaining: true)
        XCTAssertEqual(prepared.inputs, [otherCoin])
        XCTAssertEqual(wallet.prepares, ["sendAll bcrt1qown @1750 [\(parent):1]"])
        wallet.spendableCoins = []
        do {
            _ = try await send.prepareCancel(attempt, onlyRemaining: true)
            XCTFail("built a cancel without a coin")
        } catch {
            XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, .coinsChanged, "\(error)")
        }
        XCTAssertEqual(wallet.prepares.count, 1)
    }

    // MARK: - A coin that is gone for good

    private let grandparent = OnchainOutpoint(txid: String(repeating: "f1", count: 32), vout: 3)
    private let rival = String(repeating: "f2", count: 32)

    /// The transaction that paid `coin` lost its own coin to `rival`, which is six blocks deep.
    private func loseTheCoin(depth: UInt32 = 6) {
        wallet.spendableCoins = []
        wallet.broadcastRecords = []
        wallet.tipHeight = 105
        wallet.listedTransactions = [FakeOnchainWallet.transaction(rival, confirmed: true, height: 105 - depth + 1)]
        store(parent, spends: [grandparent], outputs: [(address, 1734)])
        store(rival, spends: [grandparent], outputs: [(address, 1000)])
    }

    private func assertGone(_ expected: Bool, _ attempt: OnchainSendAttempt? = nil, _ message: String = "", line: UInt = #line) async throws {
        let isGone = try await send.isCoinGone(attempt ?? self.attempt())
        XCTAssertEqual(isGone, expected, message, line: line)
    }

    func testACoinWhoseTransactionLostItsOwnCoinSixBlocksDeepIsGone() async throws {
        loseTheCoin()
        try await assertGone(true)
        loseTheCoin(depth: 5)
        try await assertGone(false, "one block less")
        loseTheCoin()
        wallet.tipHeight = 50
        try await assertGone(false, "a height above the tip")
        loseTheCoin()
        wallet.listedTransactions = [FakeOnchainWallet.transaction(rival)]
        try await assertGone(false, "not in a block")
    }

    private func assertGone(_ expected: Bool, _ message: String, line: UInt = #line) async throws {
        try await assertGone(expected, nil, message, line: line)
    }

    func testACoinIsNotGoneWithoutProof() async throws {
        loseTheCoin()
        details[parent] = nil
        try await assertGone(false, "what the parent spent is not known")
        loseTheCoin()
        store(rival, spends: [OnchainOutpoint(txid: grandparent.txid, vout: 9)], outputs: [(address, 1000)])
        try await assertGone(false, "another coin")
        loseTheCoin()
        wallet.listedTransactions?.append(FakeOnchainWallet.transaction(parent, confirmed: true, height: 90))
        try await assertGone(false, "the parent is confirmed")
        loseTheCoin()
        wallet.spendableCoins = [FakeOnchainWallet.coin(parent, vout: 0)]
        try await assertGone(false, "the coin can be spent")
        loseTheCoin()
        for state in [OnchainBroadcastState.unknown, .accepted] {
            wallet.broadcastRecords = [row(original, state)]
            try await assertGone(false, "a version may be on the network")
        }
        wallet.broadcastRecords = [row(original, .dropped)]
        try await assertGone(true, "a dropped one cannot come back either")
        open.value = false
        do {
            _ = try await send.isCoinGone(attempt())
            XCTFail("the wallet was closed")
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen, "\(error)")
        }
    }

    func testAChainThatMovedDuringTheReadProvesNothing() async throws {
        loseTheCoin()
        var reads = 0
        wallet.tipHash = {
            reads += 1
            return "\(reads)"
        }
        do {
            _ = try await send.isCoinGone(attempt())
            XCTFail("another tip")
        } catch {
            XCTAssertEqual(error as? OnchainSendAbandonError, .syncUnavailable)
        }
    }

    func testEveryVersionHasToSpendTheCoinThatIsGone() async throws {
        loseTheCoin()
        try await assertGone(true, attemptWithSmallerVersion(), "both spend the first coin")
        var restored = attemptWithSmallerVersion()
        restored.restoredFromBackup = true
        try await assertGone(false, restored, "another phone can have made one without it")
        var other = attemptWithSmallerVersion()
        other.recoveryContext?.candidateInputs?[second] = [OnchainOutpoint(txid: third, vout: 0)]
        try await assertGone(false, other, "the second spends only a coin of another transaction")
        var unknown = attemptWithSmallerVersion()
        unknown.recoveryContext?.candidateInputs?[second] = nil
        try await assertGone(false, unknown, "nothing tells what the second spends")
        // One bitkit-core made counts too
        wallet.broadcastRecords = [row(third, .dropped, replaces: second)]
        try await assertGone(false, attemptWithSmallerVersion(), "nor what the third spends")
        store(third, spends: [coin], outputs: [(address, 900)])
        try await assertGone(true, attemptWithSmallerVersion(), "the third spends it as well")
    }

    func testWithoutTheHeightOfTheCoinsTransactionNothingIsLeftOut() async throws {
        wallet.spendableCoins = []
        // The coin's transaction is not listed, or not in a block: no bound. The phone's clock plays no part.
        for parents in [[], [FakeOnchainWallet.transaction(parent)]] {
            reads = LinkLog()
            memory = OnchainSpenderMemory()
            wallet.listedTransactions = parents + [FakeOnchainWallet.transaction(third, confirmed: true, height: 1)]
            store(third, spends: [coin], outputs: [(address, 900)])
            let spender = try await send.confirmedSpender(of: [coin], notIn: [original])
            XCTAssertEqual(spender?.txid, third)
        }
    }

    func testOfSeveralCoinsTheLowestBlockBounds() async throws {
        wallet.spendableCoins = []
        let other = OnchainOutpoint(txid: second, vout: 1)
        wallet.listedTransactions = [
            FakeOnchainWallet.transaction(parent, confirmed: true, height: 500),
            FakeOnchainWallet.transaction(second, confirmed: true, height: 300),
            FakeOnchainWallet.transaction(third, confirmed: true, height: 400),
        ]
        store(third, spends: [other], outputs: [(address, 900)])
        let spender = try await send.confirmedSpender(of: [coin, other], notIn: [original])
        XCTAssertEqual(spender?.txid, third, "It spends the coin of block 300, below the other coin's block")
    }

    func testATransactionReadAndFoundUnrelatedIsNotReadAgain() async throws {
        wallet.spendableCoins = []
        let unrelated = String(repeating: "d4", count: 32)
        let withoutDetails = String(repeating: "e5", count: 32)
        wallet.listedTransactions = [
            FakeOnchainWallet.transaction(unrelated, confirmed: true, height: 700),
            FakeOnchainWallet.transaction(withoutDetails, confirmed: true, height: 600),
        ]
        store(unrelated, spends: [OnchainOutpoint(txid: parent, vout: 9)], outputs: [(address, 900)])
        var spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)
        XCTAssertEqual(reads.children, [unrelated, withoutDetails])

        // The next search reads only the one whose details were missing, and finds it once they are stored
        store(withoutDetails, spends: [coin], outputs: [(address, 900)])
        spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertEqual(spender?.txid, withoutDetails)
        XCTAssertEqual(reads.children, [unrelated, withoutDetails, withoutDetails])

        // Other coins are another search: what was unrelated to the first may spend these
        let other = OnchainOutpoint(txid: parent, vout: 9)
        spender = try await send.confirmedSpender(of: [other], notIn: [original])
        XCTAssertEqual(spender?.txid, unrelated)
    }

    func testASpenderIsNeverRemembered() async throws {
        wallet.spendableCoins = []
        wallet.listedTransactions = [FakeOnchainWallet.transaction(third, confirmed: true)]
        store(third, spends: [coin], outputs: [(address, 900)])
        for _ in 0 ..< 2 {
            let spender = try await send.confirmedSpender(of: [coin], notIn: [original])
            XCTAssertEqual(spender?.txid, third)
        }
    }

    // The rule both wallets search by

    func testTheLowestBlockOfASpenderIsTheLowestBlockOfACoinsTransaction() {
        let other = OnchainOutpoint(txid: second, vout: 1)
        let heights = [parent: UInt32(500), second: 300]
        XCTAssertEqual(OnchainSpenderMemory.lowestSpenderHeight(of: [coin, other]) { heights[$0] }, 300)
        XCTAssertEqual(OnchainSpenderMemory.lowestSpenderHeight(of: [coin]) { heights[$0] }, 500)
        // One height is not known: no bound
        XCTAssertEqual(OnchainSpenderMemory.lowestSpenderHeight(of: [coin, OnchainOutpoint(txid: third, vout: 0)]) { heights[$0] }, 0)
        XCTAssertEqual(OnchainSpenderMemory.lowestSpenderHeight(of: []) { heights[$0] }, 0)
    }

    func testTheMemoryHoldsOneSetOfCoinsAndForgetsOnReset() {
        let memory = OnchainSpenderMemory()
        memory.add([third.uppercased()], unrelatedTo: [coin])
        memory.add([], unrelatedTo: [OnchainOutpoint(txid: second, vout: 1)])
        XCTAssertEqual(memory.unrelated(to: [coin]), [third], "An empty read changes nothing")
        XCTAssertTrue(memory.unrelated(to: [OnchainOutpoint(txid: second, vout: 1)]).isEmpty)
        memory.add([second], unrelatedTo: [OnchainOutpoint(txid: second, vout: 1)])
        XCTAssertTrue(memory.unrelated(to: [coin]).isEmpty, "Other coins start the memory again")
        memory.reset()
        XCTAssertTrue(memory.unrelated(to: [OnchainOutpoint(txid: second, vout: 1)]).isEmpty)
    }

    func testASegwitAddressIsTheSameInUpperAndLowerCase() {
        let spender = OnchainSpender(
            txid: third, feeSats: nil,
            outputs: [.init(address: "BCRT1QRECIPIENT", sats: 900), .init(address: "2N3oefVeg6stiTb5Kh3ozCSkaqmx91FDbsm", sats: 50)]
        )
        XCTAssertEqual(spender.paidSats(to: "bcrt1qrecipient"), 900)
        XCTAssertEqual(spender.paidSats(to: "BCRT1QRECIPIENT"), 900)
        XCTAssertEqual(spender.paidSats(to: "2N3oefVeg6stiTb5Kh3ozCSkaqmx91FDbsm"), 50)
        XCTAssertNil(spender.paidSats(to: "2n3oefveg6stitb5kh3ozcskaqmx91fdbsm"), "Base58 is compared as written")
    }

    func testAWalletThatStillHasEveryCoinIsNotReadFurther() async throws {
        wallet.spendableCoins = [FakeOnchainWallet.spendableCoin(coin)]
        wallet.listTransactionsError = OnchainWalletError.Internal(reason: "must not be read")
        let spender = try await send.confirmedSpender(of: [coin], notIn: [original])
        XCTAssertNil(spender)
    }

    // MARK: - Child links

    func testAChildIsNamedWithTheOneTransactionItSpends() async throws {
        let mixed = String(repeating: "d4", count: 32)
        wallet.broadcastRecords = [
            row(second, .accepted, kind: .cpfp), row(third, .accepted, kind: .cpfp), row(mixed, .accepted, kind: .cpfp),
            row(original, .accepted),
        ]
        // Two outputs of the one parent
        store(second, spends: [coin, OnchainOutpoint(txid: parent.uppercased(), vout: 1)], outputs: [("bcrt1qmine", 900)])
        // Coins of two transactions: not a child as bitkit-core builds one, so nothing is marked boosted
        store(mixed, spends: [coin, OnchainOutpoint(txid: original, vout: 0)], outputs: [("bcrt1qmine", 900)])
        let children = try await send.cpfpChildren()
        XCTAssertEqual(children.map(\.child), [second], "a child without stored details waits for a later call")
        XCTAssertEqual(children.first?.parents, [parent])
        XCTAssertEqual(children.first?.isDropped, false)

        wallet.broadcastRecords[0].state = .dropped
        let dropped = try await send.cpfpChildren()
        XCTAssertEqual(dropped.map(\.child), [second])
        XCTAssertEqual(dropped.first?.isDropped, true)
    }

    // MARK: - Errors

    func testEveryWalletErrorHasAReason() {
        let cases: [(OnchainWalletError, Bitkit.OnchainError.Kind)] = [
            (.InsufficientFunds, .insufficientFunds),
            (.UneconomicalOutputs, .coinsNotWorthFee),
            (.InputsAlreadySpent, .coinsSpent),
            (.UtxoNotSpendable, .coinsChanged),
            (.TooManyUnconfirmedAncestors, .tooManyUnconfirmed),
            (.ReplacementFeeTooLow(minSatPerKwu: 3001), .replacementFeeTooLow(minSatsPerVByte: 13, minSatPerKwu: 3001)),
            (.FeeRateTooLow(minSatPerKwu: 3001), .feeRateTooLow(minSatsPerVByte: 13, minSatPerKwu: 3001)),
            (.TransactionMayFundChannel, .mayFundChannel),
            (.NoChangeOutput, .nothingForFee),
            (.TransactionNotReplaceable, .useCpfp),
            (.Timeout, .connection),
            (.WalletStopped, .notReady),
            (.PreparedSendAlreadyBroadcast, .other),
        ]
        for (error, kind) in cases {
            XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, kind, "\(error)")
        }
        XCTAssertEqual(Bitkit.OnchainError.of(OnchainWalletScanOwed())?.kind, .notReady)
        XCTAssertEqual(Bitkit.OnchainError.of(OnchainWalletNotOpen())?.kind, .notReady)
        XCTAssertNil(Bitkit.OnchainError.of(CancellationError()))
        // What stopped a send, however it is wrapped
        let stopped = PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.InputsAlreadySpent)
        XCTAssertEqual(Bitkit.OnchainError.of(stopped)?.kind, .coinsSpent)
        XCTAssertEqual(Bitkit.OnchainError.of(OnchainSendAttemptError.preDispatch(OnchainWalletError.InputsAlreadySpent))?.kind, .coinsSpent)
        XCTAssertNil(Bitkit.OnchainError.of(OnchainSendAttemptError.preDispatch(CancellationError())))
    }
}

/// Whether the wallet of a test is still the one the service has open.
final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class OpenFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = true

    var value: Bool {
        get { lock.withLock { isOpen } }
        set { lock.withLock { isOpen = newValue } }
    }
}

/// `OnchainWalletService` as the send journal's wallet: the ready check, what the journal reads of the open wallet,
/// and the link of a boosted transaction to its child.
final class OnchainWalletServiceSendTests: XCTestCase {
    private var directory: URL!
    private var core: FakeOnchainCore!
    private var settings: FakeSettings!
    private var floorStore: OnchainRevealFloorStore!
    private var links: LinkLog!
    private let unlinks = LinkLog()
    private var service: OnchainWalletService!

    private let txid = String(repeating: "a1", count: 32)
    private let parent = String(repeating: "ef", count: 32)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("onchain-send-\(UUID().uuidString)")
        let directory = try XCTUnwrap(directory)
        let log = CallLog()
        core = FakeOnchainCore(log: log)
        settings = FakeSettings(directory: directory, log: log)
        try settings.markCreated()
        floorStore = OnchainRevealFloorStore(fileUrl: { directory.appendingPathComponent("wallet\($0)/floors/floors.json") })
        links = LinkLog()
        var environment = settings.seam
        let parent = parent
        environment.transactionDetails = { txid in
            BitkitCore.TransactionDetails(
                walletId: WalletScope.default, txId: txid, amountSats: 0,
                inputs: [TxInput(txid: parent, vout: 0, scriptsig: "", witness: [], sequence: 0)], outputs: []
            )
        }
        environment.linkCpfpChild = { [links] child, parents in links?.add(child, parents) }
        environment.unlinkCpfpChild = { [unlinks] child, parents in unlinks.add(child, parents) }
        service = OnchainWalletService(core: core.seam, environment: environment, floorStore: floorStore, createdMark: settings.createdMark)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func attempt(isMaxAmount: Bool = false) -> OnchainSendAttempt {
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil, address: "bcrt1qto",
            amountSats: 1234, isMaxAmount: isMaxAmount, status: .unknown, txid: txid
        )
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainOutpoint(txid: parent, vout: 0)], satsPerVbyte: 2, paymentIdentity: nil, candidateTxids: [txid],
            candidateFeeRates: [txid: 2], candidateFeeSats: [txid: 300]
        )
        return attempt
    }

    /// The service over a wallet that has the second of the attempt's two coins left, with what the app knows of it.
    private func walletWithACoinMissing(_ readiness: LockedValue<OnchainReadiness>) async throws -> (FakeOnchainWallet, OnchainSendAttempt) {
        var environment = settings.seam
        let (parent, payment) = (parent, txid)
        environment.transactionDetails = { txid in
            // The wallet never saw the payment
            txid == payment ? nil : BitkitCore.TransactionDetails(
                walletId: WalletScope.default, txId: txid, amountSats: 0,
                inputs: [TxInput(txid: String(repeating: "77", count: 32), vout: 0, scriptsig: "", witness: [], sequence: 0)],
                outputs: txid != parent ? [] : ["bcrt1ptaproot", "bcrt1qnative"].enumerated().map {
                    TxOutput(scriptpubkey: "", scriptpubkeyType: nil, scriptpubkeyAddress: $1, value: 1000, n: UInt32($0))
                }
            )
        }
        environment.readiness = { readiness.value }
        service = OnchainWalletService(core: core.seam, environment: environment, floorStore: floorStore, createdMark: settings.createdMark)
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.listedTransactions = []
        wallet.broadcastRecords = []
        wallet.spendableCoins = [FakeOnchainWallet.coin(parent)]
        var attempt = attempt()
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainOutpoint(txid: parent, vout: 0), OnchainOutpoint(txid: parent, vout: 1)], satsPerVbyte: 2, paymentIdentity: nil,
            candidateTxids: [txid], candidateFeeRates: [txid: 2], candidateFeeSats: [txid: 300]
        )
        return (wallet, attempt)
    }

    func testOnlyACompleteViewWithTheTypeOfTheMissingCoinOnLetsTheRestCancel() async throws {
        settings.addressTypes = (.nativeSegwit, [.taproot])
        var complete = OnchainReadiness.ready
        complete.lastSyncAt = Date()
        let readiness = LockedValue(complete)
        let (wallet, attempt) = try await walletWithACoinMissing(readiness)
        var can = try await service.canCancelWithRemainingCoins(attempt, syncsFirst: false)
        XCTAssertTrue(can)
        XCTAssertFalse(wallet.calls.contains("sync"))
        can = try await service.canCancelWithRemainingCoins(attempt, syncsFirst: true)
        XCTAssertTrue(can)
        XCTAssertTrue(wallet.calls.contains("sync"))

        settings.addressTypes = (.nativeSegwit, [.nativeSegwit])
        can = try await service.canCancelWithRemainingCoins(attempt, syncsFirst: false)
        XCTAssertFalse(can, "the coin of a type that is off only seems to be missing")
        settings.addressTypes = (.taproot, [])
        can = try await service.canCancelWithRemainingCoins(attempt, syncsFirst: false)
        XCTAssertTrue(can)

        complete.scanOwed = true
        readiness.value = complete
        can = try await service.canCancelWithRemainingCoins(attempt, syncsFirst: false)
        XCTAssertFalse(can)
        complete.scanOwed = false
        readiness.value = complete
        var other = attempt
        other.restoredFromBackup = true
        can = try await service.canCancelWithRemainingCoins(other, syncsFirst: false)
        XCTAssertFalse(can, "another phone can have made a version with only the missing coin")
        // Another confirmed transaction decides by itself
        wallet.listedTransactions = [FakeOnchainWallet.transaction(String(repeating: "f2", count: 32), confirmed: true, height: 5)]
        can = try await service.canCancelWithRemainingCoins(attempt, syncsFirst: false)
        XCTAssertTrue(can, "it spends another coin")
    }

    func testOnlyAFreshViewTellsThatACoinIsGone() async throws {
        var fresh = OnchainReadiness.ready
        let readiness = LockedValue(fresh)
        let (wallet, attempt) = try await walletWithACoinMissing(readiness)
        // The coins' transaction and this one spend the same coin
        wallet.tipHeight = 20
        wallet.spendableCoins = []
        wallet.listedTransactions = [FakeOnchainWallet.transaction(String(repeating: "f2", count: 32), confirmed: true, height: 10)]
        var isGone = try await service.isCoinGone(attempt)
        XCTAssertFalse(isGone, "no sync in this run of the app")
        fresh.lastSyncAt = Date()
        readiness.value = fresh
        isGone = try await service.isCoinGone(attempt)
        XCTAssertTrue(isGone)
        fresh.lastSyncFailed = true
        readiness.value = fresh
        isGone = try await service.isCoinGone(attempt)
        XCTAssertFalse(isGone)
    }

    func testAWalletThatOwesAScanBuildsNothing() async throws {
        let wallet = core.willOpen()
        try settings.forgetCreation()
        _ = try await service.open(walletIndex: 0)
        let calls: [(String, () async throws -> Void)] = [
            ("send", { _ = try await self.service.prepareSend(address: "bcrt1qto", amountSats: 1, satsPerVByte: 1, utxos: nil, deadline: nil) }),
            ("sendAll", { _ = try await self.service.prepareSendAll(address: "bcrt1qto", satsPerVByte: 1, utxos: nil, deadline: nil) }),
            ("retry", { _ = try await self.service.prepareRetry(self.attempt(), satsPerVByte: 3, deadline: nil) }),
            ("cancel", { _ = try await self.service.prepareCancel(self.attempt()) }),
            ("bump", { _ = try await self.service.prepareBumpFeeByRbf(txid: self.txid, satsPerVByte: 3) }),
            ("child", { _ = try await self.service.prepareAccelerateByCpfp(txid: self.txid, satsPerVByte: 3) }),
        ]
        for (name, call) in calls {
            do {
                try await call()
                XCTFail("\(name) was built while a scan is owed")
            } catch {
                XCTAssertEqual(Bitkit.OnchainError.of(error)?.kind, .notReady, "\(name): \(error)")
            }
        }
        XCTAssertTrue(wallet.prepares.isEmpty)
        // What only reads still answers
        let status = try await service.broadcastStatus(txids: [txid])
        XCTAssertEqual(status, .unlisted)
    }

    func testAReadyWalletBuildsAndBroadcasts() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let prepared = try await service.prepareSend(address: "bcrt1qto", amountSats: 1234, satsPerVByte: 2, utxos: nil, deadline: nil)
        let outcome = try await prepared.broadcast()
        XCTAssertEqual(outcome, .accepted(txid: prepared.txid))
        XCTAssertEqual(wallet.prepares, ["send bcrt1qto 1234 @500 nil"])
    }

    func testEventsAreAppliedAndTheWalletSyncsWhileABroadcastWaitsForItsAnswer() async throws {
        let built = FakePreparedSend()
        let hold = Hold()
        built.onBroadcast = { await hold.wait() }
        let wallet = core.willOpen()
        wallet.onPrepare = { _ in built }
        _ = try await service.open(walletIndex: 0)
        let prepared = try await service.prepareSend(address: "bcrt1qto", amountSats: 1234, satsPerVByte: 2, utxos: nil, deadline: nil)
        let sending = Task { try await prepared.broadcast() }
        await hold.waitUntilReached()

        try await service.drainEvents()
        try await service.sync()
        XCTAssertTrue(wallet.calls.contains("sync"))

        hold.release()
        let outcome = try await sending.value
        XCTAssertEqual(outcome, .accepted(txid: prepared.txid))
    }

    /// The open wallet with the attempt's payment dropped, and the journal that holds the attempt.
    private func droppedPayment(isMaxAmount: Bool = false) async throws
        -> (wallet: FakeOnchainWallet, store: MemoryAttemptStore, journal: OnchainSendAttemptService, attempt: OnchainSendAttempt)
    {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.listedTransactions = []
        wallet.broadcastRecords = [OnchainPendingBroadcast(
            txid: txid, state: .dropped, kind: isMaxAmount ? .sendAll : .send, feeSats: 300, replacesTxid: nil, createdAt: 1, lastAttemptAt: 1,
            attempts: 1
        )]
        let attempt = attempt(isMaxAmount: isMaxAmount)
        let store = MemoryAttemptStore()
        try store.save([attempt])
        let journal = OnchainSendAttemptService(
            store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil }, isWalletComplete: { true }, applyEvents: {}
        )
        return (wallet, store, journal, attempt)
    }

    private func retry(
        _ journal: OnchainSendAttemptService, _ attempt: OnchainSendAttempt, rate: UInt32 = 2,
        approve: (Bitkit.PreparedOnchainSend) async throws -> Void = { _ in }, authorize: () async throws -> Void = {}
    ) async throws -> OnchainSendOutcome {
        try await journal.retrySamePayment(
            using: service, context: OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid),
            satsPerVbyte: rate, approvePrepared: approve, authorize: { _, _ in try await authorize() }
        )
    }

    func testADroppedPaymentThatIsTakenAgainClosesItsAttemptAndTheNextSendGoesOut() async throws {
        for isMaxAmount in [false, true] {
            let (wallet, store, journal, attempt) = try await droppedPayment(isMaxAmount: isMaxAmount)
            var approvedFee: UInt64?
            let outcome = try await retry(journal, attempt, approve: { approvedFee = $0.miningFeeSats })
            XCTAssertEqual(outcome, .accepted(txid: txid))
            XCTAssertEqual(approvedFee, 300)
            XCTAssertEqual(wallet.rebroadcasts, [txid])
            XCTAssertTrue(wallet.prepares.isEmpty)
            let closed = try XCTUnwrap(store.snapshot().first)
            XCTAssertEqual(closed.status, .accepted)
            XCTAssertEqual(closed.recoveryContext, attempt.recoveryContext, "no new version, rate or fee")
            XCTAssertEqual(closed.amountSats, attempt.amountSats)

            try await journal.acknowledgeLocalFollowup(txid: txid)
            let next = try await journal.send(
                using: service, address: "bcrt1qto", amountSats: 1234, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false
            )
            XCTAssertEqual(next, .accepted(txid: FakePreparedSend().id))
            try await service.stop()
        }
    }

    func testARefusedRetryOfADroppedPaymentKeepsTheAttemptAndItsVersion() async throws {
        let (wallet, store, journal, attempt) = try await droppedPayment()
        wallet.onRebroadcast = { .refused(txid: $0, reason: .missingInputs) }
        do {
            let outcome = try await retry(journal, attempt)
            XCTFail("\(outcome)")
        } catch let OnchainSendAttemptError.retryRefused(reason) {
            XCTAssertEqual(reason, "missingInputs")
        }
        XCTAssertEqual(store.snapshot(), [attempt])
    }

    func testARetryOfADroppedPaymentWithoutAConnectionChangesNothing() async throws {
        let (wallet, store, journal, attempt) = try await droppedPayment()
        wallet.onRebroadcast = { _ in throw OnchainWalletError.Connection(reason: "refused") }
        do {
            let outcome = try await retry(journal, attempt)
            XCTFail("\(outcome)")
        } catch OnchainSendAttemptError.preDispatch {}
        XCTAssertEqual(store.snapshot(), [attempt])
        XCTAssertEqual(wallet.broadcastRecords.first?.state, .dropped)
    }

    /// Nothing of the app holds a sync back between the last read of the record and the call. bitkit-core then hands the
    /// same transaction over once more, and the next sync settles the attempt.
    func testAPaymentFoundAgainRightBeforeItIsHandedOverIsSettledByTheNextSync() async throws {
        let (wallet, store, journal, attempt) = try await droppedPayment()
        let found = OnchainPendingBroadcast(
            txid: txid, state: .accepted, kind: .send, feeSats: 300, replacesTxid: nil, createdAt: 1, lastAttemptAt: 1, attempts: 1
        )
        wallet.onRebroadcast = { .unknown(txid: $0) }
        let outcome = try await retry(journal, attempt, authorize: {
            var reads = 0
            // The journal settles once before the hand-over, and the second read is the last look at the record
            wallet.onListRead = { [weak wallet] read in
                guard read == .records else { return }
                reads += 1
                if reads == 2 {
                    wallet?.onListRead = nil
                    wallet?.broadcastRecords = [found]
                }
            }
        })
        XCTAssertEqual(wallet.rebroadcasts, [txid])
        XCTAssertTrue(wallet.prepares.isEmpty)
        // The settle after an unknown answer reads what the sync found
        XCTAssertEqual(outcome, .accepted(txid: txid))
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
        XCTAssertEqual(store.snapshot().first?.recoveryContext, attempt.recoveryContext)
    }

    func testAPaymentHandedOverAgainWithoutAnAnswerIsSettledByTheSyncThatFindsIt() async throws {
        let (wallet, store, journal, attempt) = try await droppedPayment()
        wallet.onRebroadcast = { .unknown(txid: $0) }
        let outcome = try await retry(journal, attempt)
        XCTAssertEqual(outcome, .unknown(txid: txid))
        XCTAssertEqual(wallet.broadcastRecords.first?.state, .unknown)
        XCTAssertEqual(store.snapshot(), [attempt])

        wallet.broadcastRecords[0].state = .accepted
        let settled = try await journal.settle(using: service)
        XCTAssertEqual(settled, txid)
        XCTAssertEqual(store.snapshot().first?.status, .accepted)
    }

    func testADroppedPaymentIsNotSentAgainWithoutApprovalOrPin() async throws {
        let (wallet, store, journal, attempt) = try await droppedPayment()
        do {
            _ = try await retry(journal, attempt, approve: { _ in throw CancellationError() })
            XCTFail("sent without approval")
        } catch is CancellationError {}
        do {
            _ = try await retry(journal, attempt, authorize: { throw CancellationError() })
            XCTFail("sent without the PIN")
        } catch is CancellationError {}
        XCTAssertTrue(wallet.rebroadcasts.isEmpty)
        XCTAssertEqual(store.snapshot(), [attempt])
    }

    func testAnAttemptStaysUnknownWithItsCoinsWhenTheWalletStopsDuringEitherReadAfterAFailedBroadcast() async throws {
        for stopsDuring in FakeOnchainWallet.ListRead.allCases {
            let built = FakePreparedSend()
            let wallet = core.willOpen()
            wallet.listedTransactions = []
            wallet.onPrepare = { _ in built }
            _ = try await service.open(walletIndex: 0)
            built.broadcastError = OnchainWalletError.Connection(reason: "refused")
            built.onBroadcast = { [service] in
                wallet.onListRead = { read in
                    if read == stopsDuring {
                        try? await service?.stop()
                    }
                }
            }
            let store = MemoryAttemptStore()
            let followup = RecordingFollowup()
            let journal = OnchainSendAttemptService(
                store: store, localFollowup: followup, winningFee: { _ in nil }, isWalletComplete: { true }, applyEvents: {}
            )

            let outcome = try await journal.send(
                using: service, address: "bcrt1qto", amountSats: 1234, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: false
            )

            XCTAssertEqual(outcome, .unknown(txid: built.id), "\(stopsDuring)")
            XCTAssertNil(service.sendingWallet, "\(stopsDuring) was not read")
            let kept = try XCTUnwrap(store.snapshot().first, "\(stopsDuring)")
            XCTAssertEqual(kept.status, .unknown)
            XCTAssertEqual(kept.txid, built.id)
            XCTAssertEqual(kept.recoveryContext?.inputs, [OnchainOutpoint(txid: parent, vout: 0)])
            XCTAssertEqual(built.cancels, 0, "\(stopsDuring): the coins were freed")
            XCTAssertEqual(followup.unstaged, [])
        }
    }

    func testAPreparedSendOfAWalletThatWasStoppedSendsNothing() async throws {
        let built = FakePreparedSend()
        let wallet = core.willOpen()
        wallet.onPrepare = { _ in built }
        _ = try await service.open(walletIndex: 0)
        let prepared = try await service.prepareSend(address: "bcrt1qto", amountSats: 1234, satsPerVByte: 2, utxos: nil, deadline: nil)
        try await service.stop()
        do {
            _ = try await prepared.broadcast()
            XCTFail("broadcast on a stopped wallet")
        } catch is PreparedOnchainSendNotSubmitted {
            XCTAssertEqual(built.broadcasts, 0)
        }
    }

    func testTheJournalReadsTheOpenWalletWithoutWaiting() async throws {
        XCTAssertNil(service.sendingWallet)
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 2)
        XCTAssertEqual(service.currentWalletIndex, 2)
        XCTAssertTrue(service.sendingWallet === wallet)
        try await service.stop()
        XCTAssertNil(service.sendingWallet)
    }

    func testTheStopHookRunsWhileTheWalletIsStillOpen() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let seen = OpenFlag()
        seen.value = false
        service.beforeWalletStops { [service] in seen.value = service?.sendingWallet === wallet }
        try await service.stop()
        XCTAssertTrue(seen.value)
    }

    func testACancelSyncsBeforeItJudgesAndReportsASyncThatFailed() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.listedTransactions = [FakeOnchainWallet.transaction(parent, confirmed: true)]
        let allowed = try await service.candidatesNeverReachedNetwork(attempt())
        XCTAssertTrue(allowed)
        XCTAssertTrue(wallet.calls.contains("sync"))

        wallet.syncError = OnchainWalletError.Connection(reason: "down")
        do {
            _ = try await service.candidatesNeverReachedNetwork(attempt())
            XCTFail("judged without a sync")
        } catch {
            XCTAssertEqual(error as? OnchainSendAbandonError, .syncUnavailable)
        }
    }

    func testACancelBuiltAgainUsesTheAddressOfItsFirstBuild() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let release = FakePreparedSend()
        release.coins = [OnchainOutPoint(txid: parent, vout: 0)]
        release.fee = 900
        var fails = 1
        wallet.onPrepare = { _ in
            if fails > 0 {
                fails -= 1
                throw OnchainWalletError.Connection(reason: "down")
            }
            return release
        }
        let cancelled = attempt()
        _ = try? await service.prepareCancel(cancelled)
        _ = try await service.prepareCancel(cancelled)
        _ = try await service.prepareCancel(cancelled)
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("newAddress") }.count, 1, "A failed build and a second tap reveal nothing more")
        XCTAssertEqual(Set(wallet.prepares.map { $0.split(separator: " ")[1] }).count, 1)

        // Another attempt has its own address
        _ = try await service.prepareCancel(attempt())
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("newAddress") }.count, 2)

        // A wallet opened again starts over
        try await service.stop()
        let reopened = core.willOpen()
        reopened.onPrepare = { _ in release }
        _ = try await service.open(walletIndex: 0)
        _ = try await service.prepareCancel(cancelled)
        XCTAssertEqual(reopened.calls.filter { $0.hasPrefix("newAddress") }.count, 1)
    }

    /// The address is asked of the wallet that is open by then, which is another one here.
    func testACancelTakesNoAddressFromAWalletThatWasOpenedMeanwhile() async throws {
        let release = FakePreparedSend()
        release.coins = [OnchainOutPoint(txid: parent, vout: 0)]
        release.fee = 900
        let first = core.willOpen()
        let other = core.willOpen()
        let reopened = core.willOpen()
        for wallet in [first, other, reopened] {
            wallet.onPrepare = { _ in release }
        }
        _ = try await service.open(walletIndex: 0)
        let cancelled = attempt()
        let service = try XCTUnwrap(service)
        var cancel: Task<Bitkit.PreparedOnchainSend, Error>?
        service.beforeWalletStops {
            guard cancel == nil else { return }
            // Begins on the first wallet, then waits for the turn that opens the other one
            cancel = Task { try await service.prepareCancel(cancelled) }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        core.storeExists = false
        try settings.markCreated(walletIndex: 1)
        _ = try await service.open(walletIndex: 1)
        do {
            _ = try await XCTUnwrap(cancel).value
            XCTFail("built a cancel")
        } catch {
            XCTAssertTrue(error is OnchainWalletNotOpen, "\(error)")
        }
        XCTAssertEqual(other.calls.filter { $0.hasPrefix("newAddress") }.count, 1, "The other wallet was not asked")
        XCTAssertEqual(first.prepares + other.prepares, [])

        // The first wallet, opened again, pays to an address of its own
        core.storeExists = true
        _ = try await service.open(walletIndex: 0)
        _ = try await service.prepareCancel(cancelled)
        XCTAssertEqual(reopened.calls.filter { $0.hasPrefix("newAddress") }.count, 1)
        XCTAssertEqual(reopened.prepares.count, 1)
    }

    func testACancelDuringAScanSaysSoAndIsJudgedAfterIt() async throws {
        try settings.forgetCreation()
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        let hold = Hold()
        wallet.fullScanHold = hold
        wallet.listedTransactions = [FakeOnchainWallet.transaction(parent, confirmed: true)]
        let service = try XCTUnwrap(service)
        let scan = Task { try await service.runOwedScan() }
        await hold.waitUntilReached()
        do {
            _ = try await service.candidatesNeverReachedNetwork(attempt())
            XCTFail("judged on a view from before the scan")
        } catch {
            XCTAssertTrue(error is OnchainScanRunning, "\(error)")
        }
        hold.release()
        _ = try await scan.value
        let allowed = try await service.candidatesNeverReachedNetwork(attempt())
        XCTAssertTrue(allowed)
    }

    private func ownCoin(_ vout: UInt32, _ keychain: OnchainKeychainKind, address: String?) -> OnchainWalletUtxo {
        var coin = FakeOnchainWallet.spendableCoin(OnchainOutpoint(txid: parent, vout: vout))
        coin.keychain = keychain
        coin.address = address
        return coin
    }

    /// Open, complete by an import and a sync, its scan still owed: it may send but hands out no address.
    private func openCompleteButUnscanned() async throws -> FakeOnchainWallet {
        try settings.forgetCreation()
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        try await service.importLdkIndexes()
        try await service.sync()
        let facts = try await service.facts()
        XCTAssertTrue(facts.completeOnce)
        XCTAssertTrue(facts.scanOwed)
        let release = FakePreparedSend()
        release.coins = [OnchainOutPoint(txid: parent, vout: 0), OnchainOutPoint(txid: parent, vout: 1)]
        release.fee = 900
        wallet.onPrepare = { _ in release }
        return wallet
    }

    private func attemptOfTwoCoins() -> OnchainSendAttempt {
        var attempt = attempt()
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [0, 1].map { OnchainOutpoint(txid: parent, vout: $0) }, satsPerVbyte: 2, paymentIdentity: nil,
            candidateTxids: [txid], candidateFeeRates: [txid: 2], candidateFeeSats: [txid: 300]
        )
        return attempt
    }

    func testACancelBeforeTheScanPaysToTheAddressOfAnOriginalCoinChangeFirst() async throws {
        let wallet = try await openCompleteButUnscanned()
        wallet.spendableCoins = [
            ownCoin(9, .internal, address: "bcrt1qforeign"),
            ownCoin(0, .external, address: "bcrt1qreceive"),
            ownCoin(1, .internal, address: "bcrt1qchange"),
        ]
        let cancelled = attemptOfTwoCoins()
        _ = try await service.prepareCancel(cancelled)
        // The address of the first build is kept, also when the coins are listed otherwise later
        wallet.spendableCoins = [ownCoin(0, .external, address: "bcrt1qreceive")]
        _ = try await service.prepareCancel(cancelled)
        XCTAssertEqual(wallet.prepares.map { $0.split(separator: " ")[1] }, ["bcrt1qchange", "bcrt1qchange"])

        // Another attempt takes what is listed now, and passes over a coin whose address the wallet does not name
        wallet.spendableCoins = [ownCoin(1, .internal, address: nil), ownCoin(0, .external, address: "bcrt1qreceive")]
        _ = try await service.prepareCancel(attemptOfTwoCoins())
        XCTAssertEqual(wallet.prepares.last?.split(separator: " ")[1], "bcrt1qreceive")
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("newAddress") })
    }

    func testACancelBeforeTheScanWhoseCoinsAreNotListedIsRefused() async throws {
        let wallet = try await openCompleteButUnscanned()
        wallet.spendableCoins = [ownCoin(9, .internal, address: "bcrt1qforeign"), ownCoin(0, .external, address: nil)]
        do {
            _ = try await service.prepareCancel(attemptOfTwoCoins())
            XCTFail("paid to an address that is none of the attempt's coins")
        } catch {
            XCTAssertEqual(OnchainError.of(error)?.kind, .coinsChanged, "\(error)")
        }
        XCTAssertTrue(wallet.prepares.isEmpty)
    }

    func testACancelWithAnUnreadableReservationLedgerPaysToAnOwnCoinsAddress() async throws {
        settings.reservedError = FakeFailure()
        let wallet = try await openCompleteButUnscanned()
        try await service.runOwedScan()
        do {
            _ = try await service.newAddress(account: nil)
            XCTFail("an address was handed out")
        } catch {
            XCTAssertEqual(OnchainError.of(error)?.kind, .notReady, "\(error)")
        }
        wallet.spendableCoins = [ownCoin(0, .external, address: "bcrt1qreceive")]
        _ = try await service.prepareCancel(attemptOfTwoCoins())
        XCTAssertEqual(wallet.prepares.last?.split(separator: " ")[1], "bcrt1qreceive")
    }

    func testACancelWhileASyncIsOwedPaysToAnOwnCoinsAddress() async throws {
        let wallet = try await openCompleteButUnscanned()
        try await service.runOwedScan()
        settings.reservedIndexes = [.nativeSegwit: 50]
        wallet.spendableCoins = [ownCoin(0, .external, address: "bcrt1qreceive")]
        _ = try await service.prepareCancel(attemptOfTwoCoins())
        XCTAssertEqual(wallet.prepares.last?.split(separator: " ")[1], "bcrt1qreceive")
        let facts = try await service.facts()
        XCTAssertTrue(facts.syncOwed)
        XCTAssertFalse(facts.scanOwed)
    }

    func testACancelAfterTheScanPaysToANewAddress() async throws {
        let wallet = try await openCompleteButUnscanned()
        wallet.spendableCoins = [ownCoin(1, .internal, address: "bcrt1qchange")]
        try await service.runOwedScan()
        _ = try await service.prepareCancel(attemptOfTwoCoins())
        XCTAssertEqual(wallet.calls.filter { $0.hasPrefix("newAddress") }.count, 1)
        XCTAssertNotEqual(wallet.prepares.last?.split(separator: " ")[1], "bcrt1qchange")
    }

    func testAChildIsHandedOverWithoutADestination() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        _ = try await service.prepareAccelerateByCpfp(txid: txid, satsPerVByte: 3)
        XCTAssertEqual(wallet.prepares, ["child \(txid) @750 nil"])
        XCTAssertFalse(wallet.calls.contains { $0.hasPrefix("newAddress") })
    }

    func testAChildWithoutALinkIsLinkedToTheTransactionItSpends() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.broadcastRecords = [OnchainPendingBroadcast(
            txid: txid, state: .unknown, kind: .cpfp, feeSats: 300, replacesTxid: nil, createdAt: 1, lastAttemptAt: 1, attempts: 1
        )]
        await service.repairCpfpLinks()
        XCTAssertEqual(links.all.last?.child, txid)
        XCTAssertEqual(links.all.last?.parents, [parent])
    }

    func testAChildThatWasDroppedIsTakenFromTheTransactionItSpends() async throws {
        let wallet = core.willOpen()
        _ = try await service.open(walletIndex: 0)
        wallet.broadcastRecords = [OnchainPendingBroadcast(
            txid: txid, state: .dropped, kind: .cpfp, feeSats: 300, replacesTxid: nil, createdAt: 1, lastAttemptAt: 1, attempts: 1
        )]
        await service.repairCpfpLinks()
        XCTAssertEqual(links.children, [])
        XCTAssertEqual(Set(unlinks.children), [txid], "also asked after the open")
        XCTAssertEqual(unlinks.all.first?.parents, [parent])
    }
}

final class LinkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(child: String, parents: Set<String>)] = []

    var all: [(child: String, parents: Set<String>)] {
        lock.withLock { stored }
    }

    var children: [String] {
        all.map(\.child)
    }

    func add(_ child: String, _ parents: Set<String>) {
        lock.withLock { stored.append((child, parents)) }
    }
}
