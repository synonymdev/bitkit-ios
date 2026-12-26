@testable import Bitkit
import BitkitCore
import BreezSdkSpark
import XCTest

final class SparkWithdrawalTests: XCTestCase {
    // MARK: - Quote reuse

    func testQuoteHoldsForTheSameAddressAndBalanceUntilShortlyBeforeItExpires() {
        let quote = SparkWithdrawalQuote(address: "bcrt1q-savings", balanceSats: 99901, expiresAt: 1000)

        XCTAssertTrue(quote.holds(address: "bcrt1q-savings", balanceSats: 99901, now: 900))
        XCTAssertFalse(quote.holds(address: "bcrt1q-savings", balanceSats: 99901, now: 1000 - SparkWithdrawalQuote.expiryMarginSecs))
        XCTAssertFalse(quote.holds(address: "bcrt1q-other", balanceSats: 99901, now: 900))
        XCTAssertFalse(quote.holds(address: "bcrt1q-savings", balanceSats: 100_000, now: 900))
    }

    func testEstimateNeverHolds() {
        let estimate = SparkWithdrawalQuote(address: "bcrt1q-savings", balanceSats: 99901, expiresAt: 0)

        XCTAssertFalse(estimate.holds(address: "bcrt1q-savings", balanceSats: 99901, now: 0))
    }

    // MARK: - Fee pricing

    @MainActor
    func testPricesTheFeeOncePerBalanceToOneAddress() async {
        let transfer = TransferViewModel()
        let calls = PriceCalls()
        transfer.priceSparkWithdrawal = { address in
            await calls.record(address)
            return 2190
        }

        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-first")
        await waitUntilPriced(transfer)
        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-second")
        await waitUntilPriced(transfer)

        XCTAssertEqual(transfer.sparkWithdrawFeeSats, 2190)
        let addresses = await calls.addresses
        XCTAssertEqual(addresses, ["bcrt1q-first"])

        transfer.loadSparkWithdrawFee(balanceSats: 50000, savingsAddress: "bcrt1q-second")
        await waitUntilPriced(transfer)

        let repriced = await calls.addresses
        XCTAssertEqual(repriced, ["bcrt1q-first", "bcrt1q-first"])
    }

    @MainActor
    func testGivesUpOnASlowQuoteAndPricesAgainNextTime() async {
        let transfer = TransferViewModel()
        transfer.sparkFeeTimeout = 0.1
        transfer.priceSparkWithdrawal = { _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return 2190
        }

        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-savings")
        XCTAssertTrue(transfer.isPricingSparkWithdrawal)
        await waitUntilPriced(transfer)

        XCTAssertNil(transfer.sparkWithdrawFeeSats)

        transfer.priceSparkWithdrawal = { _ in 2190 }
        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)

        XCTAssertEqual(transfer.sparkWithdrawFeeSats, 2190)
    }

    @MainActor
    func testTheFeeTimeoutEndsTheWaitWhileTheSdkCallIgnoresCancellation() async {
        let transfer = TransferViewModel()
        transfer.sparkFeeTimeout = 0.05
        // Like the Breez bridge, this call doesn't observe task cancellation.
        transfer.priceSparkWithdrawal = { _ in
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) { continuation.resume(returning: 2190) }
            }
        }
        let start = Date()

        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)

        XCTAssertFalse(transfer.isPricingSparkWithdrawal)
        XCTAssertNil(transfer.sparkWithdrawFeeSats)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    @MainActor
    func testASparkBalanceTooSmallToMoveLeavesTheChannelsToMoveByDefault() async {
        let transfer = TransferViewModel()
        transfer.priceSparkWithdrawal = { _ in 1250 }
        transfer.loadSparkWithdrawFee(balanceSats: 1000, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)

        let selection = transfer.savingsSelection(readyChannelIds: ["channel"], sparkSats: 1000)

        XCTAssertEqual(selection, SavingsSelection(channelIds: ["channel"], withdrawsSpark: false))
        XCTAssertTrue(transfer.isSparkWithdrawalPriced(withdrawsSpark: selection.withdrawsSpark), "Spark held the channels back")
    }

    @MainActor
    func testABalanceThatLeavesDustAfterItsFeeIsTooSmallToMove() async {
        let transfer = TransferViewModel()
        transfer.priceSparkWithdrawal = { _ in 1093 }

        transfer.loadSparkWithdrawFee(balanceSats: 1093 + UInt64(Env.dustLimit) - 1, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)

        XCTAssertTrue(transfer.isSparkWithdrawTooSmall)
        XCTAssertNil(transfer.sparkWithdrawFeeSats)
        XCTAssertFalse(transfer.isSparkWithdrawalPriced(withdrawsSpark: true))

        transfer.loadSparkWithdrawFee(balanceSats: 1093 + UInt64(Env.dustLimit), savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)

        XCTAssertFalse(transfer.isSparkWithdrawTooSmall)
        XCTAssertEqual(transfer.sparkWithdrawFeeSats, 1093)
    }

    @MainActor
    func testABalanceSparkRefusesToQuoteAsBelowTheMinimumIsTooSmallToMove() async {
        let transfer = TransferViewModel()
        // What the SDK answers when even its cheapest fee would leave dust.
        transfer.priceSparkWithdrawal = { _ in
            throw SdkError.InvalidInput("Amount is below the minimum of 330 sats required for this address after lowest fees of 1093 sats")
        }

        transfer.loadSparkWithdrawFee(balanceSats: 500, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)

        XCTAssertTrue(transfer.isSparkWithdrawTooSmall, "Spark stayed selected with nothing to retry")
        XCTAssertNil(transfer.sparkWithdrawFeeSats)
    }

    @MainActor
    func testAFailedQuoteMovesTheChannelsAloneUntilARetryPricesSpark() async throws {
        let transfer = TransferViewModel()
        transfer.priceSparkWithdrawal = { _ in throw URLError(.notConnectedToInternet) }
        transfer.loadSparkWithdrawFee(balanceSats: 5000, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)

        let selection = transfer.savingsSelection(readyChannelIds: ["channel"], sparkSats: 5000)
        XCTAssertEqual(selection, SavingsSelection(channelIds: ["channel"], withdrawsSpark: false))
        let withdrawn = WithdrawnFee()
        transfer.sparkBalanceSats = { 5000 }
        transfer.withdrawSpark = { _, feeSats in withdrawn.feeSats = feeSats }
        try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: selection.withdrawsSpark)
        await waitUntilEnded(transfer)
        XCTAssertNil(withdrawn.feeSats, "Spark's balance moved without a price")

        transfer.priceSparkWithdrawal = { _ in 1250 }
        transfer.loadSparkWithdrawFee(balanceSats: 5000, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)
        XCTAssertTrue(transfer.savingsSelection(readyChannelIds: ["channel"], sparkSats: 5000).withdrawsSpark)
    }

    @MainActor
    func testTheChannelsMoveAloneWhileSparksFirstQuoteIsPending() async throws {
        let transfer = TransferViewModel()
        let gate = PriceGate()
        transfer.priceSparkWithdrawal = { _ in
            await gate.wait()
            return 1250
        }
        transfer.loadSparkWithdrawFee(balanceSats: 5000, savingsAddress: "bcrt1q-savings")
        XCTAssertTrue(transfer.isPricingSparkWithdrawal)

        let shown = transfer.savingsConfirmState(readyChannelIds: ["channel"], channelsSats: 40000, sparkSats: 5000)
        let pending = shown.selection
        XCTAssertEqual(pending, SavingsSelection(channelIds: ["channel"], withdrawsSpark: false))
        XCTAssertTrue(shown.canSwipe, "The channels waited for Spark")
        XCTAssertFalse(shown.isSwipeLoading, "The swipe spins for Spark's quote")
        XCTAssertEqual(shown.headlineSats, 40000)
        XCTAssertFalse(shown.showsSparkFee)
        XCTAssertEqual(shown.sparkStaysKey, "lightning__savings_confirm__spark_pending")
        let withdrawn = WithdrawnFee()
        transfer.sparkBalanceSats = { 5000 }
        transfer.withdrawSpark = { _, feeSats in withdrawn.feeSats = feeSats }
        try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: pending.withdrawsSpark)

        await gate.open()
        await waitUntilPriced(transfer)
        await waitUntilEnded(transfer)
        XCTAssertNil(withdrawn.feeSats, "A quote that arrived after the swipe moved Spark's balance")
        let priced = transfer.savingsConfirmState(readyChannelIds: ["channel"], channelsSats: 40000, sparkSats: 5000)
        XCTAssertEqual(priced.headlineSats, 45000)
        XCTAssertTrue(priced.showsSparkFee)
        XCTAssertNil(priced.sparkStaysKey)
        XCTAssertNotEqual(priced.swipeId, shown.swipeId, "A drag that began before Spark joined would approve its fee")
    }

    @MainActor
    func testATransferRunsAndEndsWithoutItsProgressScreen() async throws {
        let transfer = await pricedTransfer()
        let withdrawn = WithdrawnFee()
        transfer.withdrawSpark = { _, feeSats in withdrawn.feeSats = feeSats }

        try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true)
        await waitUntilEnded(transfer)

        XCTAssertEqual(withdrawn.feeSats, 1470)
        XCTAssertEqual(transfer.savingsProgress, .ended(.success))
        XCTAssertFalse(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: false), "Its result was not shown yet")
        XCTAssertEqual(transfer.takeSavingsResult(), .success)
        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: false), "No transfer is possible after one ended")
    }

    @MainActor
    func testASecondCommitIsRefusedWhileATransferRuns() async throws {
        let transfer = await pricedTransfer()
        let gate = PriceGate()
        var sent = 0
        transfer.withdrawSpark = { _, _ in
            sent += 1
            await gate.wait()
        }
        try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true)
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(transfer.isSavingsTransferRunning)
        XCTAssertNil(transfer.takeSavingsResult())
        XCTAssertFalse(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: true))
        do {
            try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true)
            XCTFail("A second transfer was committed while one runs")
        } catch {
            XCTAssertTrue(error is SavingsCommitRefused, "Unexpected error: \(error)")
        }

        await gate.open()
        await waitUntilEnded(transfer)
        XCTAssertEqual(sent, 1)
    }

    @MainActor
    func testAFailedWithdrawalEndsTheTransferWithItsResult() async throws {
        let transfer = await pricedTransfer()
        transfer.withdrawSpark = { _, _ in throw URLError(.notConnectedToInternet) }

        try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true)
        await waitUntilEnded(transfer)

        XCTAssertNotNil(transfer.sparkWithdrawError)
        XCTAssertEqual(transfer.takeSavingsResult(), .sparkFailed(channelsMoved: false))
        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: false))
    }

    @MainActor
    func testAFailedWithdrawalIsToldOnceWhetherProgressIsOpenOrNot() async throws {
        let transfer = await pricedTransfer()
        transfer.withdrawSpark = { _, _ in throw URLError(.notConnectedToInternet) }
        var messages: [String] = []
        transfer.onSavingsFailure = { messages.append($0) }

        for isOpen in [true, false] {
            messages = []
            try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true)
            transfer.isSavingsProgressVisible = { isOpen }
            await waitUntilEnded(transfer)
            transfer.isSavingsProgressVisible = { true }
            XCTAssertEqual(transfer.takeSavingsResult(), .sparkFailed(channelsMoved: false), "The result is kept for the next visit")
            XCTAssertEqual(messages, [transfer.sparkWithdrawError])
        }
    }

    @MainActor
    func testInterruptedClosesAreToldOnlyWhileProgressIsClosed() async {
        let transfer = TransferViewModel()
        var messages: [String] = []
        transfer.onSavingsFailure = { messages.append($0) }

        for isOpen in [true, false] {
            // No node runs in the tests, so the close fails.
            XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [.mock(isChannelReady: true)], withdrawsSpark: false))
            transfer.isSavingsProgressVisible = { isOpen }
            await waitUntilEnded(transfer)
            transfer.isSavingsProgressVisible = { true }
            XCTAssertEqual(transfer.takeSavingsResult(), .channelsInterrupted)
            XCTAssertEqual(messages.count, isOpen ? 0 : 1)
        }

        XCTAssertFalse(messages.contains { $0.contains("<accent>") })
    }

    @MainActor
    func testARefusedCommitStartsNoTransfer() {
        let transfer = TransferViewModel()

        XCTAssertFalse(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: true))

        XCTAssertFalse(transfer.isSavingsTransferRunning)
    }

    @MainActor
    func testSparkAloneCannotBeSwipedUntilItIsPriced() async {
        let transfer = TransferViewModel()
        let gate = PriceGate()
        transfer.priceSparkWithdrawal = { _ in
            await gate.wait()
            return 1250
        }
        transfer.loadSparkWithdrawFee(balanceSats: 5000, savingsAddress: "bcrt1q-savings")

        let pending = transfer.savingsConfirmState(readyChannelIds: [], channelsSats: 0, sparkSats: 5000)
        XCTAssertFalse(pending.canSwipe)
        XCTAssertTrue(pending.isSwipeLoading)
        XCTAssertTrue(pending.showsSparkFee)

        await gate.open()
        await waitUntilPriced(transfer)
        let priced = transfer.savingsConfirmState(readyChannelIds: [], channelsSats: 0, sparkSats: 5000)
        XCTAssertTrue(priced.canSwipe)
        XCTAssertFalse(priced.isSwipeLoading)
    }

    @MainActor
    func testAQuoteThatFailsAtTheSwipeLeavesTheChannelsToMoveAlone() async {
        let transfer = await pricedTransfer()
        transfer.priceSparkWithdrawal = { _ in throw URLError(.notConnectedToInternet) }

        do {
            try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true)
            XCTFail("The swipe committed without a price")
        } catch {}

        XCTAssertNil(transfer.sparkWithdrawFeeSats)
        XCTAssertEqual(
            transfer.savingsSelection(readyChannelIds: ["channel"], sparkSats: 99901),
            SavingsSelection(channelIds: ["channel"], withdrawsSpark: false)
        )
    }

    @MainActor
    func testCommitWaitsForTheSparkFee() {
        let transfer = TransferViewModel()

        let committed = transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: true)

        XCTAssertFalse(committed, "A Spark withdrawal was committed with no fee shown")
        XCTAssertNil(transfer.savingsProgress)
    }

    @MainActor
    func testNoSecondCommitWhileTheSwipeRepricesTheSparkFee() async throws {
        let transfer = TransferViewModel()
        transfer.priceSparkWithdrawal = { _ in 2190 }
        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)
        let gate = PriceGate()
        transfer.priceSparkWithdrawal = { _ in
            await gate.wait()
            return 2190
        }

        let recheck = Task { try await transfer.recheckSparkWithdrawFee() }
        try await Task.sleep(nanoseconds: 50_000_000)
        let committedDuringRecheck = transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: true)
        await gate.open()
        _ = try await recheck.value

        XCTAssertFalse(committedDuringRecheck, "A second commit landed while the swipe was repricing")
        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: true))
    }

    @MainActor
    func testTheSwipeResetsWhenSparksBalanceChangesDuringItsRecheck() async throws {
        let transfer = TransferViewModel()
        transfer.priceSparkWithdrawal = { _ in 2190 }
        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)
        let recheckGate = PriceGate()
        transfer.priceSparkWithdrawal = { _ in
            await recheckGate.wait()
            return 2190
        }

        let swipe = Task { try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true) }
        try await Task.sleep(nanoseconds: 50_000_000)
        let repriceGate = PriceGate()
        transfer.priceSparkWithdrawal = { _ in
            await repriceGate.wait()
            return 2300
        }
        // A receive lands during the recheck, so the confirm screen prices the new balance.
        transfer.loadSparkWithdrawFee(balanceSats: 120_000, savingsAddress: "bcrt1q-savings")
        await recheckGate.open()

        do {
            try await swipe.value
            XCTFail("The swipe committed while Spark's new balance was being priced")
        } catch {
            XCTAssertTrue(error is SavingsCommitRefused, "Unexpected error: \(error)")
        }
        await repriceGate.open()
        await waitUntilPriced(transfer)
        XCTAssertEqual(transfer.sparkWithdrawFeeSats, 2300)
    }

    @MainActor
    func testTheSwipeResetsWhenSparksNewBalanceIsPricedBeforeItsRecheckReturns() async throws {
        let transfer = TransferViewModel()
        transfer.sparkReadsSavingsChain = { true }
        transfer.priceSparkWithdrawal = { _ in 2190 }
        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)
        let recheckGate = PriceGate()
        transfer.priceSparkWithdrawal = { _ in
            await recheckGate.wait()
            return 2190
        }

        let swipe = Task { try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true) }
        try await Task.sleep(nanoseconds: 50_000_000)
        // A receive lands during the recheck, and the confirm screen prices the new balance before the recheck returns.
        transfer.priceSparkWithdrawal = { _ in 2300 }
        transfer.loadSparkWithdrawFee(balanceSats: 120_000, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)
        XCTAssertEqual(transfer.sparkWithdrawFeeSats, 2300)
        await recheckGate.open()

        do {
            try await swipe.value
            XCTFail("The swipe committed at a fee it did not recheck")
        } catch {
            XCTAssertTrue(error is SavingsCommitRefused, "Unexpected error: \(error)")
        }
        XCTAssertNil(transfer.savingsProgress, "A transfer started at a fee the swipe did not approve")
    }

    @MainActor
    func testTheSwipeWithdrawsSparkAtTheFeeItConfirmedWhenSparkIsPricedAgainBeforeTheWithdrawal() async throws {
        let transfer = await pricedTransfer()

        let withdrawnFeeSats = try await feeWithdrawnWhenRepriced(transfer) {
            try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true)
        }

        XCTAssertEqual(withdrawnFeeSats, 1470, "Spark withdrew at a fee priced after the swipe")
    }

    @MainActor
    func testCommitWithdrawsSparkAtTheFeeShownWhenSparkIsPricedAgainBeforeTheWithdrawal() async throws {
        let transfer = await pricedTransfer()

        let withdrawnFeeSats = try await feeWithdrawnWhenRepriced(transfer) {
            XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: true))
        }

        XCTAssertEqual(withdrawnFeeSats, 1470, "Spark withdrew at a fee priced after the commit")
    }

    @MainActor
    func testSparkIsNotWithdrawnToASavingsAddressOnAnotherChain() async {
        let transfer = await pricedTransfer()
        // A regtest Savings wallet reads its own chain unless Spark is pointed at it.
        transfer.sparkReadsSavingsChain = { false }
        let withdrawn = WithdrawnFee()
        transfer.sparkBalanceSats = { 40000 }
        transfer.withdrawSpark = { _, feeSats in withdrawn.feeSats = feeSats }

        XCTAssertTrue(transfer.onTransferToSavingsConfirm(channels: [], withdrawsSpark: true))
        await waitUntilEnded(transfer)

        XCTAssertNil(withdrawn.feeSats, "Spark sent its balance to a Savings address on another chain")
        XCTAssertNotNil(transfer.sparkWithdrawError, "the withdrawal was skipped without telling the user")
    }

    @MainActor
    private func pricedTransfer() async -> TransferViewModel {
        let transfer = TransferViewModel()
        transfer.sparkReadsSavingsChain = { true }
        transfer.sparkBalanceSats = { 40000 }
        transfer.priceSparkWithdrawal = { _ in 1470 }
        transfer.loadSparkWithdrawFee(balanceSats: 40000, savingsAddress: "bcrt1q-savings")
        await waitUntilPriced(transfer)
        return transfer
    }

    /// A receive lands right after the commit, so the confirm screen prices Spark's new balance before the withdrawal runs.
    @MainActor
    private func feeWithdrawnWhenRepriced(_ transfer: TransferViewModel, commit: () async throws -> Void) async throws -> UInt64? {
        let withdrawn = WithdrawnFee()
        transfer.withdrawSpark = { _, feeSats in withdrawn.feeSats = feeSats }
        try await commit()
        transfer.priceSparkWithdrawal = { _ in 1620 }
        transfer.loadSparkWithdrawFee(balanceSats: 52000, savingsAddress: "bcrt1q-savings")
        await waitUntilEnded(transfer)
        return withdrawn.feeSats
    }

    @MainActor
    private func waitUntilEnded(_ transfer: TransferViewModel, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 250 where transfer.isSavingsTransferRunning {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(transfer.isSavingsTransferRunning, "The transfer did not end", file: file, line: line)
    }

    // MARK: - Failed withdrawal

    // MARK: - Failed withdrawal

    func testFailedSparkWithdrawalIsShownAndNamesWhetherChannelsMoved() {
        XCTAssertEqual(
            SavingsTransferOutcome.resolve(sparkFailed: true, movedChannels: true, channelsFailedToClose: false),
            .sparkFailed(channelsMoved: true)
        )
        XCTAssertEqual(
            SavingsTransferOutcome.resolve(sparkFailed: true, movedChannels: false, channelsFailedToClose: false),
            .sparkFailed(channelsMoved: false)
        )
        XCTAssertEqual(
            SavingsTransferOutcome.resolve(sparkFailed: false, movedChannels: true, channelsFailedToClose: false),
            .success
        )
        XCTAssertEqual(
            SavingsTransferOutcome.resolve(sparkFailed: true, movedChannels: true, channelsFailedToClose: true),
            .channelsInterrupted
        )
    }

    // MARK: - Withdrawal receipt

    func testWithdrawalReceiptIsMatchedByItsTxid() {
        let listed = [SparkWithdrawal(txid: "listed", amountSats: 97711, feeSats: 2190)]

        XCTAssertTrue(SparkManager.isWithdrawal(txid: "sent", sent: ["sent"], withdrawals: []))
        XCTAssertTrue(SparkManager.isWithdrawal(txid: "listed", sent: [], withdrawals: listed))
        XCTAssertFalse(SparkManager.isWithdrawal(txid: "payment", sent: ["sent"], withdrawals: listed))
    }

    func testASparkWithdrawalIsNeverBoosted() {
        let pending = Payment(
            id: "pending",
            paymentType: .send,
            status: .pending,
            amount: 20000,
            fees: 300,
            timestamp: 1,
            method: .withdraw,
            details: .withdraw(txId: "listed", vout: 0, destinationAddress: "bcrt1qcontact"),
            conversionDetails: nil
        )

        XCTAssertTrue(SparkManager.isSparkWithdrawal(txid: "contact", isSent: true, known: ["contact"], payments: []))
        XCTAssertTrue(
            SparkManager.isSparkWithdrawal(txid: "listed", isSent: true, known: [], payments: [pending]),
            "a pending withdrawal Spark lists can't be boosted"
        )
        XCTAssertFalse(SparkManager.isSparkWithdrawal(txid: "savings", isSent: true, known: ["contact"], payments: [pending]))
    }

    func testASparkWithdrawalsSavingsReceiptCanStillBeBoosted() {
        XCTAssertFalse(
            SparkManager.isSparkWithdrawal(txid: "transfer", isSent: false, known: ["transfer"], payments: []),
            "Savings owns the output a Spark withdrawal pays it, so its receipt keeps CPFP"
        )
    }

    // MARK: - Payout confirmation

    /// Spark lists a withdrawal completed once its provider took the payout on, before it is mined, so only a payout
    /// output the chain lists in a block confirms its activity.
    func testACompletedContactWithdrawalIsConfirmedOnlyOnceThePayoutIsMined() async {
        let payouts = SparkManager.completedContactPayouts(
            [
                withdrawal(txId: "mined", status: .completed),
                withdrawal(txId: "mempool", status: .completed),
                withdrawal(txId: "unlisted", status: .completed),
                withdrawal(txId: "pending", status: .pending),
                withdrawal(txId: "savings", status: .completed),
            ],
            contactWithdrawals: ["mined", "mempool", "unlisted", "pending"]
        )
        let marked = TxIds()

        await SparkManager.confirmMinedPayouts(
            payouts,
            needsConfirmation: { _ in true },
            unspentOutputs: { _ in [Self.output(txId: "mined", confirmations: 1), Self.output(txId: "mempool", confirmations: 0)] },
            isMined: { _ in false },
            markConfirmed: { await marked.insert($0) }
        )

        let confirmed = await marked.ids
        XCTAssertEqual(confirmed, ["mined"], "a payout still in the mempool or not yet broadcast stays unconfirmed")
    }

    /// A payout the contact spent before Bitkit saw it mined no longer lists as unspent, so its transaction is asked.
    func testAPayoutTheContactAlreadySpentIsConfirmedFromItsTransaction() async {
        let marked = TxIds()

        await SparkManager.confirmMinedPayouts(
            [SparkManager.ContactPayout(txId: "spent", vout: 1, address: "bcrt1qcontact")],
            needsConfirmation: { _ in true },
            unspentOutputs: { _ in [] },
            isMined: { $0 == "spent" },
            markConfirmed: { await marked.insert($0) }
        )

        let confirmed = await marked.ids
        XCTAssertEqual(confirmed, ["spent"])
    }

    func testAPayoutIsConfirmedFromItsTransactionWhenElectrumFails() async {
        let marked = TxIds()

        await SparkManager.confirmMinedPayouts(
            [SparkManager.ContactPayout(txId: "mined", vout: 1, address: "bcrt1qcontact")],
            needsConfirmation: { _ in true },
            unspentOutputs: { _ in throw URLError(.timedOut) },
            isMined: { $0 == "mined" },
            markConfirmed: { await marked.insert($0) }
        )

        let confirmed = await marked.ids
        XCTAssertEqual(confirmed, ["mined"], "a failed Electrum read should fall back to the payout transaction's status")
    }

    func testAPayoutListedUnspentIsNotAskedAboutByItsTransaction() async {
        let asked = TxIds()

        await SparkManager.confirmMinedPayouts(
            [SparkManager.ContactPayout(txId: "mempool", vout: 1, address: "bcrt1qcontact")],
            needsConfirmation: { _ in true },
            unspentOutputs: { _ in [Self.output(txId: "mempool", confirmations: 0)] },
            isMined: { txId in
                await asked.insert(txId)
                return true
            },
            markConfirmed: { _ in }
        )

        let lookedUp = await asked.ids
        XCTAssertTrue(lookedUp.isEmpty, "the unspent list already says the payout is in the mempool")
    }

    func testAConfirmedContactWithdrawalIsNotLookedUpAgain() async {
        let lookups = TxIds()

        await SparkManager.confirmMinedPayouts(
            [SparkManager.ContactPayout(txId: "mined", vout: 0, address: "bcrt1qcontact")],
            needsConfirmation: { _ in false },
            unspentOutputs: { address in
                await lookups.insert(address)
                return []
            },
            isMined: { txId in
                await lookups.insert(txId)
                return true
            },
            markConfirmed: { _ in }
        )

        let looked = await lookups.ids
        XCTAssertTrue(looked.isEmpty)
    }

    private func withdrawal(txId: String, status: BreezSdkSpark.PaymentStatus) -> BreezSdkSpark.Payment {
        Payment(
            id: txId,
            paymentType: .send,
            status: status,
            amount: 20000,
            fees: 300,
            timestamp: 1,
            method: .withdraw,
            details: .withdraw(txId: txId, vout: 1, destinationAddress: "bcrt1qcontact"),
            conversionDetails: nil
        )
    }

    private static func output(txId: String, confirmations: UInt32) -> AccountUtxo {
        AccountUtxo(
            txid: txId,
            vout: 1,
            amount: 20000,
            blockHeight: confirmations > 0 ? 100 : 0,
            address: "bcrt1qcontact",
            path: "",
            confirmations: confirmations,
            coinbase: false,
            own: false,
            required: nil
        )
    }

    @MainActor
    private func waitUntilPriced(_ transfer: TransferViewModel) async {
        for _ in 0 ..< 100 where transfer.isPricingSparkWithdrawal {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

private actor PriceCalls {
    private(set) var addresses: [String] = []

    func record(_ address: String) {
        addresses.append(address)
    }
}

private actor PriceGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

@MainActor
private final class WithdrawnFee {
    var feeSats: UInt64?
}

private actor TxIds {
    private(set) var ids: [String] = []

    func insert(_ id: String) {
        ids.append(id)
    }
}
