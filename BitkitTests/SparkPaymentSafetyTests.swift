@testable import Bitkit
import BreezSdkSpark
import LDKNode
import XCTest

@MainActor
final class SparkPaymentSafetyTests: XCTestCase {
    private struct RefreshFailed: Error {}

    // MARK: - Start

    func testAStartWhileConnectedDoesNotRewriteEveryActivity() async throws {
        var upserts: [String: Int] = [:]
        var synced = false
        let sync = { ["a", "b"].forEach { upserts[$0, default: 0] += 1 } }

        for _ in 0 ..< 2 {
            synced = try await SparkManager.startConnected(activitiesSynced: synced, refresh: {}, syncActivities: sync)
        }

        XCTAssertEqual(upserts, ["a": 1, "b": 1])
    }

    func testAStartWhoseRefreshFailedLeavesTheActivitySyncToTheNext() async throws {
        var syncs = 0
        var synced = false

        do {
            synced = try await SparkManager.startConnected(
                activitiesSynced: synced,
                refresh: { throw RefreshFailed() },
                syncActivities: { syncs += 1 }
            )
            XCTFail("Expected the refresh to fail")
        } catch {}
        synced = try await SparkManager.startConnected(activitiesSynced: synced, refresh: {}, syncActivities: { syncs += 1 })

        XCTAssertTrue(synced)
        XCTAssertEqual(syncs, 1)
    }

    func testAStartWhoseActivityWriteFailedSyncsTheActivitiesAgain() async throws {
        let payments = ["a", "b"].map { lightningPayment(type: .receive, status: .completed, id: $0) }
        var writes: [String: Int] = [:]
        var failing: Set = ["b"]
        var synced = false
        let sync = {
            try await SparkManager.recordAll(payments) { payment in
                writes[payment.id, default: 0] += 1
                return !failing.contains(payment.id)
            }
        }

        do {
            synced = try await SparkManager.startConnected(activitiesSynced: synced, refresh: {}, syncActivities: sync)
        } catch {}
        XCTAssertFalse(synced, "A sync that failed to save a payment was marked complete")
        failing = []
        synced = try await SparkManager.startConnected(activitiesSynced: synced, refresh: {}, syncActivities: sync)

        XCTAssertTrue(synced)
        XCTAssertEqual(writes, ["a": 2, "b": 2])
    }

    func testAPaymentThatFailedToSaveIsWrittenAgainAtTheNextRefresh() {
        let payments = [
            lightningPayment(type: .receive, status: .completed, id: "receive"),
            lightningPayment(type: .send, status: .completed, id: "send"),
            lightningPayment(type: .send, status: .completed, id: "fee-now-known"),
            lightningPayment(type: .receive, status: .completed, id: "saved"),
        ]

        let again = SparkManager.paymentsToRecordAgain(
            payments,
            unsaved: ["receive", "send"],
            recordedWithoutFee: ["fee-now-known"]
        )

        XCTAssertEqual(again.map(\.id), ["receive", "send", "fee-now-known"])
    }

    // MARK: - Settled payment events

    func testSettledPaymentIsRecordedAndEmittedEvenWhenTheRefreshFails() async {
        var steps: [String] = []

        await SparkManager.handleSettledPayment(
            lightningPayment(type: .send, status: .completed),
            record: { _ in steps.append("record") },
            emit: { event in
                if case .successful = event {
                    steps.append("emit")
                }
            },
            refresh: {
                steps.append("refresh")
                throw RefreshFailed()
            }
        )

        XCTAssertEqual(steps, ["record", "emit", "refresh"])
    }

    func testReceivedPaymentEmitsItsPaymentEvent() {
        let event = SparkManager.paymentEvent(for: lightningPayment(type: .receive, status: .completed))

        guard case let .received(_, paymentHash, amountMsat) = event else {
            return XCTFail("Expected a receive, got \(String(describing: event))")
        }
        XCTAssertEqual(paymentHash, "hash")
        XCTAssertEqual(amountMsat, 1_000_000)
    }

    // MARK: - Withdrawal

    func testSentWithdrawalSucceedsWhenTheRefreshAfterItFails() async throws {
        var refreshed = false

        try await SparkManager.settleWithdrawal(status: .pending) {
            refreshed = true
            throw RefreshFailed()
        }

        XCTAssertTrue(refreshed)
    }

    func testWithdrawalSparkReportsFailedFails() async {
        do {
            try await SparkManager.settleWithdrawal(status: .failed) {}
            XCTFail("Expected Spark's failed status to fail the withdrawal")
        } catch {}
    }

    func testWithdrawalFeeAboveTheShownFeeIsRefused() throws {
        XCTAssertNoThrow(try SparkManager.checkWithdrawalFee(2190, shownFeeSats: 2190))
        XCTAssertNoThrow(try SparkManager.checkWithdrawalFee(2000, shownFeeSats: 2190))
        XCTAssertThrowsError(try SparkManager.checkWithdrawalFee(2191, shownFeeSats: 2190)) { error in
            XCTAssertEqual(error as? SparkWithdrawalFeeIncreased, SparkWithdrawalFeeIncreased(feeSats: 2191, shownFeeSats: 2190))
        }
    }

    func testSwipeWaitsForTheSparkWithdrawalFee() {
        let transfer = TransferViewModel()

        XCTAssertFalse(transfer.savingsConfirmState(sparkSats: 99901).canSwipe)

        transfer.sparkWithdrawFeeSats = 2190

        XCTAssertTrue(transfer.savingsConfirmState(sparkSats: 99901).canSwipe)
    }

    func testRecheckShowsTheHigherFeeAndAsksAgain() async throws {
        let transfer = TransferViewModel()
        let fee = FeeQuotes([2190, 2500])
        transfer.priceSparkWithdrawal = { _ in await fee.next() }
        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-savings")
        for _ in 0 ..< 100 where transfer.isPricingSparkWithdrawal {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(transfer.sparkWithdrawFeeSats, 2190)

        do {
            try await transfer.recheckSparkWithdrawFee()
            XCTFail("Expected the higher fee to ask for another swipe")
        } catch let increase as SparkWithdrawalFeeIncreased {
            XCTAssertEqual(increase.shownFeeSats, 2190)
        }
        XCTAssertEqual(transfer.sparkWithdrawFeeSats, 2500)
    }

    func testWithdrawalSendsWithTheShownFeeAsItsCap() async throws {
        let transfer = TransferViewModel()
        transfer.priceSparkWithdrawal = { _ in 2190 }
        transfer.sparkBalanceSats = { 99901 }
        var sent: (String, UInt64)?
        transfer.withdrawSpark = { sent = ($0, $1) }
        transfer.sparkReadsSavingsChain = { true }
        transfer.loadSparkWithdrawFee(balanceSats: 99901, savingsAddress: "bcrt1q-savings")
        for _ in 0 ..< 100 where transfer.isPricingSparkWithdrawal {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        transfer.onTransferToSavingsConfirm()

        for _ in 0 ..< 100 where transfer.isSavingsTransferRunning {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(sent?.0, "bcrt1q-savings")
        XCTAssertEqual(sent?.1, 2190)
    }

    // MARK: - Transfer to spending minimum

    func testTransferMustStayClaimableAtTheClaimFeeCap() {
        let fees = SparkClaimFees(instantMaxSats: 500, laterSats: 300)
        let quote = { (deposit: UInt64) in
            SparkTransferQuote(address: "bcrt1q-spark", satsPerVbyte: 2, networkFeeSats: 200, depositSats: deposit, claimFees: fees)
        }

        XCTAssertFalse(quote(400).coversClaimFee, "Above the later fee but not the cap a mature claim may cost")
        XCTAssertFalse(quote(500).coversClaimFee)
        XCTAssertTrue(quote(501).coversClaimFee)
    }

    // MARK: - Error copy

    func testSdkErrorsShowAppCopy() {
        XCTAssertEqual(
            SparkErrorCopy.message(for: SdkError.InsufficientFunds(tokenIdentifier: nil), fallback: "fallback"),
            t("other__pay_insufficient_spending_description")
        )
        XCTAssertEqual(SparkErrorCopy.message(for: SdkError.SparkError("raw sdk text"), fallback: "fallback"), "fallback")
        XCTAssertEqual(
            ChannelFreeRailSendRefused(reason: "copy", underlying: SdkError.SparkError("raw sdk text")).errorDescription,
            "copy"
        )
    }

    func testSentQuoteMustStayWithinTheFeeLimit() {
        XCTAssertNoThrow(try SparkManager.checkSendFee(10, maxFeeSats: 10))
        XCTAssertNoThrow(try SparkManager.checkSendFee(500, maxFeeSats: nil))
        XCTAssertThrowsError(try SparkManager.checkSendFee(11, maxFeeSats: 10)) { error in
            XCTAssertTrue(error is Bitkit.ChannelFreeRailSendRefused)
        }
    }

    func testAFreshQuoteThatRaisesTheTotalNeedsAnotherSwipe() {
        func quote(networkFee: UInt64, instantClaimFee: UInt64) -> SparkTransferQuote {
            SparkTransferQuote(
                address: "bcrt1q-spark", satsPerVbyte: 2, networkFeeSats: networkFee, depositSats: 100_000,
                claimFees: SparkClaimFees(instantMaxSats: instantClaimFee, laterSats: 198)
            )
        }
        let approved = quote(networkFee: 200, instantClaimFee: 1190)

        // A lower claim fee doesn't offset the higher network fee that leaves savings.
        XCTAssertEqual(quote(networkFee: 400, instantClaimFee: 893).increase(over: approved, speed: .instant), 200)
        // A higher claim fee leaves less for spending.
        XCTAssertEqual(quote(networkFee: 200, instantClaimFee: 1290).increase(over: approved, speed: .instant), 100)
        // A lower network fee doesn't offset a higher claim fee that leaves less for spending.
        XCTAssertEqual(quote(networkFee: 150, instantClaimFee: 1240).increase(over: approved, speed: .instant), 50)
        XCTAssertEqual(quote(networkFee: 150, instantClaimFee: 1190).increase(over: approved, speed: .instant), 0)
        XCTAssertEqual(approved.increase(over: approved, speed: .instant), 0)
    }

    func testHardwareTransferBelowTheClaimFeeNamesTheMinimum() {
        let quote = SparkTransferQuote(
            address: "bcrt1q-spark", satsPerVbyte: 20, networkFeeSats: 300, depositSats: 1000,
            claimFees: SparkClaimFees(instantMaxSats: 2178, laterSats: 1980)
        )

        XCTAssertFalse(quote.coversClaimFee)
        XCTAssertTrue(quote.belowClaimFeeMessage.contains(CurrencyFormatter.formatSats(2179)))
    }

    func testSendMustFitTheQuotedFee() {
        XCTAssertTrue(SparkManager.fitsBalance(amountSats: 9000, feeSats: 572, balanceSats: 9572))
        XCTAssertFalse(SparkManager.fitsBalance(amountSats: 9001, feeSats: 572, balanceSats: 9572))
        XCTAssertFalse(SparkManager.fitsBalance(amountSats: UInt64.max, feeSats: 1, balanceSats: UInt64.max))
    }

    func testChainFundingNeedsSparkToReadBitkitsChain() {
        XCTAssertTrue(SparkManager.readsBitkitChain(network: .bitcoin, chainServiceUrl: nil))
        XCTAssertFalse(SparkManager.readsBitkitChain(network: .regtest, chainServiceUrl: nil), "Spark's regtest never sees the deposit")
        XCTAssertTrue(SparkManager.readsBitkitChain(network: .regtest, chainServiceUrl: "http://127.0.0.1:3002"))
    }

    func testSavingsAreReadOnTheSavedServer() {
        let chain = "http://\(Env.e2eLocalHost):23090/api"
        let electrum = "tcp://\(Env.e2eLocalHost):60001"
        for (saved, reads) in [(electrum, true), ("tcp://other.example:60001", false)] {
            XCTAssertEqual(
                SparkManager.readsSavingsChain(fixtureURL: chain, savedElectrumURL: saved, hardwareElectrumURL: electrum), reads, saved
            )
        }
    }

    /// The next foreground or network return tries again, as after any start that failed.
    func testSparkDoesNotStartWhileItMayNotAndOwesTheStart() async throws {
        let spark = SparkManager.shared
        try XCTSkipUnless(spark.isSupported)
        let mayStart = spark.mayStart
        defer { spark.mayStart = mayStart }
        var asked = 0
        spark.mayStart = {
            asked += 1
            return false
        }
        await spark.start(walletIndex: 97)
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(spark.hasStartFailed)
        XCTAssertFalse(spark.hasConnectFailed)
        XCTAssertFalse(spark.isReady)
    }

    /// Recovery disconnects once the connect ended that the start waits for too, so the start can go on after it.
    func testAStartThatGoesOnAfterADisconnectDoesNotRegisterTheRail() {
        let spark = SparkManager.shared
        let lightning = Bitkit.LightningService.shared
        let (mayStart, rail, history) = (spark.mayStart, lightning.channelFreeRail, lightning.channelFreePaymentHistory)
        defer {
            spark.mayStart = mayStart
            lightning.channelFreeRail = rail
            lightning.channelFreePaymentHistory = history
        }
        lightning.channelFreeRail = nil
        lightning.channelFreePaymentHistory = nil

        for (isConnected, isAllowed) in [(false, true), (true, false)] {
            spark.mayStart = { isAllowed }
            XCTAssertThrowsError(try spark.registerRail(isConnected: isConnected))
            XCTAssertNil(lightning.channelFreeRail)
            XCTAssertNil(lightning.channelFreePaymentHistory)
        }
    }

    func testASendSparkFailedWhileTheAppWasClosedIsReleasedAtTheNextSync() {
        let payments = [
            lightningPayment(type: .send, status: .failed, hash: "failed"),
            lightningPayment(type: .send, status: .failed, hash: "retried"),
            lightningPayment(type: .send, status: .pending, hash: "retried"),
            lightningPayment(type: .receive, status: .failed, hash: "received"),
            lightningPayment(type: .send, status: .completed, hash: "paid"),
        ]

        XCTAssertEqual(SparkManager.failedSendHashes(payments), ["failed"])
    }

    func testASparkRetryThatReturnsWhileTheSyncReadsSparksListKeepsItsHold() async throws {
        let service = Bitkit.LightningService.shared
        let store = service.railAttemptsStore
        service.railAttemptsStore = try XCTUnwrap(UserDefaults(suiteName: "SparkPaymentSafetyTests"))
        service.forgetRailAttempts()
        defer {
            service.forgetRailAttempts()
            service.railAttemptsStore = store
        }
        service.recordRailAttempt(paymentHash: "failed")
        service.recordRailAttempt(paymentHash: "retried")

        await SparkManager.releaseFailedSendHolds {
            // The user retries one invoice, and the retry returns, while this list, which still shows it failed, is read.
            service.recordRailAttempt(paymentHash: "retried")
            return ["failed", "retried"].map { self.lightningPayment(type: .send, status: .failed, hash: $0) }
        }

        XCTAssertEqual(service.railAttemptsStore.stringArray(forKey: "channelFreeRailAttemptedPaymentHashes"), ["retried"])
    }

    func testASparkRetryInFlightWhenTheSyncReadsSparksListKeepsItsHoldAfterItEnds() async throws {
        let service = Bitkit.LightningService.shared
        let store = service.railAttemptsStore
        service.railAttemptsStore = try XCTUnwrap(UserDefaults(suiteName: "SparkPaymentSafetyTests"))
        service.forgetRailAttempts()
        defer {
            service.endRailSend(paymentHash: "retried")
            service.forgetRailAttempts()
            service.railAttemptsStore = store
        }
        service.recordRailAttempt(paymentHash: "retried")
        XCTAssertTrue(service.beginRailSend(paymentHash: "retried"))

        await SparkManager.releaseFailedSendHolds {
            // The retry recorded before this list ends while the list, which still shows it failed, is read.
            service.endRailSend(paymentHash: "retried")
            return [self.lightningPayment(type: .send, status: .failed, hash: "retried")]
        }

        XCTAssertEqual(service.railAttemptsStore.stringArray(forKey: "channelFreeRailAttemptedPaymentHashes"), ["retried"])
    }

    private func lightningPayment(
        type: PaymentType,
        status: BreezSdkSpark.PaymentStatus,
        hash: String = "hash",
        id: String = "id"
    ) -> Payment {
        Payment(
            id: id,
            paymentType: type,
            status: status,
            amount: 1000,
            fees: 2,
            timestamp: 1,
            method: .lightning,
            details: .lightning(
                description: nil,
                invoice: "lnbcrt1",
                destinationPubkey: "pubkey",
                htlcDetails: SparkHtlcDetails(paymentHash: hash, preimage: "preimage", expiryTime: 0, status: .preimageShared),
                lnurlPayInfo: nil,
                lnurlWithdrawInfo: nil,
                lnurlReceiveMetadata: nil,
                conversionInfo: nil
            ),
            conversionDetails: nil
        )
    }
}

private actor FeeQuotes {
    private var fees: [UInt64]

    init(_ fees: [UInt64]) {
        self.fees = fees
    }

    func next() -> UInt64 {
        fees.count > 1 ? fees.removeFirst() : fees[0]
    }
}

extension SparkPaymentSafetyTests {
    func testSparkCountsAsSyncedOnlyAfterASyncThisRun() {
        // After a relaunch the SDK reports no sync error until this run's first sync ends, and keeps the last sync time.
        XCTAssertFalse(
            SparkManager.hasSynced(after: nil, syncedThisRun: false, lastSyncFailed: false, lastSyncedAt: 2000),
            "a relaunched wallet's unsynced list was read as complete"
        )
        XCTAssertFalse(SparkManager.hasSynced(after: 1000, syncedThisRun: false, lastSyncFailed: false, lastSyncedAt: 2000))
        XCTAssertTrue(SparkManager.hasSynced(after: 1000, syncedThisRun: true, lastSyncFailed: false, lastSyncedAt: 2000))
        XCTAssertFalse(SparkManager.hasSynced(after: nil, syncedThisRun: true, lastSyncFailed: true, lastSyncedAt: 2000))
    }

    func testSparkCountsAsSyncedOnlyOnceAWalletSyncSucceeded() {
        // The SDK reports no error before any sync ends, and sets its sync time only on a wallet sync that succeeded,
        // while it also reports Synced for a partial or skipped sync.
        XCTAssertFalse(
            SparkManager.hasSynced(after: nil, syncedThisRun: true, lastSyncFailed: false, lastSyncedAt: nil),
            "a list no wallet sync filled was read as complete"
        )
    }
}

// MARK: - Exit hold

extension SparkPaymentSafetyTests {
    func testAnExitStartingWhileASendPreparesSendsNothing() async {
        var isExiting = false
        let spends = SparkSpends { isExiting }
        var sent = false

        // The exit starts while the send prepares, after any check the send made before it.
        isExiting = true
        do {
            try await spends.run { sent = true }
            XCTFail("a send went out once an exit held Spark")
        } catch {
            XCTAssertTrue(error is Bitkit.ChannelFreeRailSendRefused)
        }

        XCTAssertFalse(sent)
        XCTAssertEqual(spends.inFlight, 0)
    }

    func testAnExitStartWaitsForASendAlreadyPastItsExitCheck() async throws {
        var isExiting = false
        let spends = SparkSpends { isExiting }
        var release: CheckedContinuation<Void, Never>?
        let send = Task { @MainActor in
            try await spends.run {
                await withCheckedContinuation { release = $0 }
            }
        }
        while release == nil {
            await Task.yield()
        }

        isExiting = true
        var isIdle = false
        let idle = Task { @MainActor in
            try await spends.holdForExit(timeout: 120)
            isIdle = true
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertFalse(isIdle, "the exit start went on while a send past its check still spent leaves")
        release?.resume()
        try await send.value
        try await idle.value
        XCTAssertTrue(isIdle)
    }

    func testRecoveryDisconnectsSparkOnceTheRunningSendEndedAndAdmitsNoOther() async throws {
        let spends = SparkSpends { false }
        var release: CheckedContinuation<Void, Never>?
        var steps: [String] = []
        let send = Task { @MainActor in
            try await spends.run {
                await withCheckedContinuation { release = $0 }
                steps.append("sent")
            }
        }
        while release == nil {
            await Task.yield()
        }

        let stop = Task { @MainActor in
            await SparkManager.stopForRecovery(spends: spends, timeout: 120, isBusy: { false }, disconnect: { steps.append("disconnect") })
        }
        while !spends.isHeld {
            await Task.yield()
        }
        do {
            try await spends.run { steps.append("second") }
            XCTFail("a send began while recovery stopped Spark")
        } catch {
            XCTAssertTrue(error is Bitkit.ChannelFreeRailSendRefused)
        }
        XCTAssertEqual(steps, [])

        release?.resume()
        try await send.value
        await stop.value
        XCTAssertEqual(steps, ["sent", "disconnect"])
        XCTAssertFalse(spends.isHeld)
    }

    func testRecoveryLeavesSparkConnectedForASendThatDoesNotEnd() async throws {
        let spends = SparkSpends { false }
        var release: CheckedContinuation<Void, Never>?
        let send = Task { @MainActor in
            try await spends.run { await withCheckedContinuation { release = $0 } }
        }
        while release == nil {
            await Task.yield()
        }

        await SparkManager.stopForRecovery(spends: spends, timeout: 0.2, isBusy: { false }, disconnect: { XCTFail("cut a running send") })

        release?.resume()
        try await send.value
    }

    func testRecoveryLeavesSparkToAWipeThatCameDuringTheWait() async {
        var asked = 0
        await SparkManager.stopForRecovery(spends: SparkSpends { false }, timeout: 1, isBusy: {
            asked += 1
            return asked > 1
        }, disconnect: { XCTFail("disconnected the next wallet") })
        XCTAssertEqual(asked, 2)
    }

    func testRecoveryLeavesSparkToAnExitOrAWipe() async {
        await SparkManager.stopForRecovery(
            spends: SparkSpends { false }, timeout: 1, isBusy: { true }, disconnect: { XCTFail("disconnected under an exit") }
        )
    }

    /// A send still sending after the wait refuses the exit start before its record exists; Spark is let go, so the
    /// user can start again once the send ended.
    func testAnExitStartIsRefusedWhileASendStaysActivePastTheWait() async throws {
        let spends = SparkSpends { false }
        var release: CheckedContinuation<Void, Never>?
        let send = Task { @MainActor in
            try await spends.run {
                await withCheckedContinuation { release = $0 }
            }
        }
        while release == nil {
            await Task.yield()
        }

        var isRefused = false
        do {
            try await spends.holdForExit(timeout: 0.3)
        } catch {
            isRefused = true
        }

        XCTAssertTrue(isRefused, "the exit start went on while a send could still spend its leaves")
        XCTAssertFalse(spends.isHeld, "Spark stayed held after the refused start")
        release?.resume()
        try await send.value
        try await spends.holdForExit(timeout: 1)
        XCTAssertTrue(spends.isHeld)
    }
}
