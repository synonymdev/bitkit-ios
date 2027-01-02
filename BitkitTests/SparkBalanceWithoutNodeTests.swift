@testable import Bitkit
import struct BitkitCore.LightningInvoice
import struct BitkitCore.OnChainInvoice
import BreezSdkSpark
import LDKNode
import os
import XCTest

/// The balance shown, and the one a payment is compared with, while the node isn't running: here it was never set up.
@MainActor
final class SparkBalanceWithoutNodeTests: XCTestCase {
    private let node = Bitkit.LightningService.shared
    private let spark = SparkManager.shared
    private let sdk = BalanceSdk()
    private let defaults = UserDefaults.standard
    private var isExiting = false
    private var transfers: Bitkit.TransferService?

    override func setUp() async throws {
        try await super.setUp()
        snapshotAppDefaultsDomain()
        // Registered first, so it outlasts the wipe in the teardown below.
        keepExitReminders()
        try keepSparkRecords()
        let (node, spark) = (node, spark)
        let (connected, stateChanged) = (spark.sdk, spark.onStateChanged)
        let (received, confirmed, stored) = (node.onchainTransactionReceived, node.onchainTransactionConfirmed, node.onchainActivityStored)
        let (started, urls, supported) = (node.nodeStarted, node.savedServerUrls, node.channelFreeRailSupported)
        let (rail, attempts, count) = (node.channelFreeRail, node.railAttemptsStore, node.storedChannelCount)
        // Runs before the snapshot above is put back, as the wipe also deletes from the app's own preferences.
        addTeardownBlock { @MainActor in
            spark.onStateChanged = nil
            // A case can end with the balance marked old, which only a synced read takes back.
            try? await spark.wipe(walletIndex: 97)
            let later = BalanceSdk()
            later.lastSyncedAt = UInt64.max / 2
            spark.sdk = later
            await spark.onSdkEvent(.synced)
            try? await spark.wipe(walletIndex: 97)
            (spark.sdk, spark.onStateChanged) = (connected, stateChanged)
            (node.onchainTransactionReceived, node.onchainTransactionConfirmed, node.onchainActivityStored) = (received, confirmed, stored)
            (node.nodeStarted, node.savedServerUrls, node.channelFreeRailSupported) = (started, urls, supported)
            (node.channelFreeRail, node.railAttemptsStore, node.storedChannelCount) = (rail, attempts, count)
            node.clearCache()
        }
        (isExiting, transfers) = (false, nil)
        // Another test can have left a deposit on its way.
        try? await spark.wipe(walletIndex: 97)
        spark.sdk = sdk
        // An update still running as the test before ended can have stored what that one's node reported, or still store it.
        WalletViewModel.forgetSatsWithoutSpark()
        node.setCachedBalancesForTesting(nil)
        node.railAttemptsStore = try makeIsolatedDefaults()
    }

    /// What a run of the node left, with 50,000 sats in Savings and what Spark held then in the totals.
    private func leave(channels: Int, spark sats: Int, isKnown: Bool = true) {
        defaults.set(channels + sats, forKey: "totalLightningSats")
        defaults.set(50000 + channels + sats, forKey: "totalBalanceSats")
        defaults.set(isKnown ? [channels, 50000 + channels, 0] : nil, forKey: WalletViewModel.satsWithoutSparkKey)
    }

    private func nodeReports(savings: UInt64, channels: UInt64 = 0) {
        node.setCachedBalancesForTesting(BalanceDetails(
            totalOnchainBalanceSats: savings, spendableOnchainBalanceSats: savings, totalAnchorChannelsReserveSats: 0,
            totalLightningBalanceSats: channels, lightningBalances: [], pendingBalancesFromChannelClosures: []
        ))
    }

    /// As the app reads a node that is set up, which also answers when its start failed or it stopped itself.
    private func readNode(isRunning: Bool, savings: UInt64, claims: [LightningBalance] = [], syncedAt: UInt64? = nil) async {
        let read = SetUpNode(isRunning: isRunning, savings: savings)
        (read.claims, read.syncedAt) = (claims, syncedAt)
        node.setNodeForTesting(read)
        await node.refreshCache()
        node.setNodeForTesting(nil)
    }

    /// The first sync to end after a transfer can have begun before it, so the total stays until the next one has ended.
    private func assertCountsFromTheSecondSync(
        _ wallet: WalletViewModel, savings: UInt64, last: Int, first: UInt64, _ message: String = "", line: UInt = #line
    ) async {
        // Read as the transfer ends and once more before the node has synced again; an address type just chosen has no time yet.
        for syncedAt in [first, first, nil, first + 10, first + 10] {
            await readNode(isRunning: true, savings: 0, syncedAt: syncedAt)
            await wallet.updateBalanceState()
            XCTAssertEqual(wallet.totalBalanceSats, last, "\(String(describing: syncedAt)) \(message)", line: line)
        }
        XCTAssertEqual(node.balances?.spendableOnchainBalanceSats, 0, "What can be sent waits for nothing \(message)", line: line)
        // Another clock on the phone changes nothing.
        await readNode(isRunning: true, savings: savings, syncedAt: first - 5)
        await wallet.updateBalanceState()
    }

    private func openWallet() throws -> WalletViewModel {
        let wallet = try WalletViewModel(
            transferService: transfers ?? Bitkit.TransferService(
                storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node
            ),
            sheetViewModel: SheetViewModel(), feeEstimatesManager: FeeEstimatesManager(),
            onchainAttemptService: OnchainSendAttemptService(store: MemoryAttemptStore()),
            // Nothing is received here, so no invoice is made.
            receiveSessionIsCurrent: OSAllocatedUnfairLock(initialState: false)
        )
        wallet.isSparkExiting = { [unowned self] in isExiting }
        return wallet
    }

    private func assertShows(_ wallet: WalletViewModel, spending: Int, line: UInt = #line) async {
        for _ in 0 ..< 200 where wallet.totalLightningSats != spending {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(wallet.totalLightningSats, spending, "Spending", line: line)
        XCTAssertEqual(wallet.totalBalanceSats, 50000 + spending, "All", line: line)
    }

    /// Whatever an update still brings has run by then.
    private func assertStays(_ wallet: WalletViewModel, spending: Int, line: UInt = #line) async {
        await wallet.updateBalanceState()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.totalLightningSats, spending, "Spending", line: line)
        XCTAssertEqual(wallet.totalBalanceSats, 50000 + spending, "All", line: line)
    }

    // MARK: Away

    func testABalanceCountsAsOldFromTheReturnUntilASyncBegunAfterIt() async {
        sdk.lastSyncedAt = now()
        spark.appEnteredBackground()
        XCTAssertTrue(spark.isBalanceFromBeforeAway)
        try? await Task.sleep(for: .milliseconds(1100))
        spark.appReturnedFromBackground()

        // A sync that ended while the app was away, whose event comes only now.
        await spark.onSdkEvent(.synced)
        XCTAssertTrue(spark.isBalanceFromBeforeAway)

        sdk.lastSyncedAt = now()
        await spark.onSdkEvent(.synced)
        XCTAssertFalse(spark.isBalanceFromBeforeAway)
    }

    func testAReturnAsksForOneSyncAndTheBalanceCountsAfterIt() async {
        spark.appReturnedFromBackground()
        for _ in 0 ..< 500 where sdk.syncsAsked == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        sdk.lastSyncedAt = sdk.syncAskedAt
        await spark.onSdkEvent(.synced)

        XCTAssertFalse(spark.isBalanceFromBeforeAway)
        XCTAssertEqual(sdk.syncsAsked, 1)
    }

    func testAReadThatFailsLeavesTheBalanceOld() async {
        spark.appReturnedFromBackground()
        sdk.lastSyncedAt = now()
        sdk.failingReads = [1]

        await spark.onSdkEvent(.synced)
        XCTAssertTrue(spark.isBalanceFromBeforeAway)

        await spark.onSdkEvent(.synced)
        XCTAssertFalse(spark.isBalanceFromBeforeAway)

        // Also one after a balance that counted: what it was to bring in is missing. The next read makes up for it.
        sdk.failingReads = [3]
        await spark.onSdkEvent(.newDeposits(newDeposits: []))
        XCTAssertTrue(spark.isBalanceFromBeforeAway, "The balance from before the failed read counts")

        await spark.refreshState()
        XCTAssertFalse(spark.isBalanceFromBeforeAway)
    }

    func testAReturnWhileASyncedBalanceIsReadLeavesItOld() async {
        for (read, isInTheSameSecond) in [(1, false), (2, true)] {
            await nextSecond()
            spark.appReturnedFromBackground()
            sdk.lastSyncedAt = now()
            sdk.heldReads = [read]
            let synced = Task { await spark.onSdkEvent(.synced) }
            await sdk.waitUntilHeld()

            if !isInTheSameSecond {
                await nextSecond()
                sdk.lastSyncedAt = now() + 60
            }
            spark.appReturnedFromBackground()
            sdk.release()
            await synced.value

            XCTAssertTrue(spark.isBalanceFromBeforeAway, "In the same second: \(isInTheSameSecond)")
        }
    }

    func testTheSyncThatClaimedADepositDoesNotCountAndOneBegunLaterDoes() async {
        (sdk.balanceSats, sdk.deposits) = (100, [deposit(sats: 9000)])
        await spark.onSdkEvent(.synced)
        XCTAssertFalse(spark.isBalanceFromBeforeAway)

        // At the start of a second, so the claiming sync and the claim fall in the same one.
        await nextSecond()
        (sdk.lastSyncedAt, sdk.deposits) = (now(), [])
        await spark.onSdkEvent(.claimedDeposits(claimedDeposits: []))
        await spark.onSdkEvent(.synced)
        XCTAssertTrue(spark.isBalanceFromBeforeAway)
        await waitForSyncs(1)
        XCTAssertGreaterThan(sdk.syncAskedAt, sdk.lastSyncedAt, "A sync begun in the claim's second would not count")

        sdk.balanceSats = 9100
        sdk.lastSyncedAt = sdk.syncAskedAt
        await spark.onSdkEvent(.synced)
        XCTAssertFalse(spark.isBalanceFromBeforeAway)
        XCTAssertEqual(spark.balanceSats, 9100)
        XCTAssertEqual(sdk.syncsAsked, 1, "The claim and the deposit gone from the list each asked for a sync")
    }

    /// Spark tells of the claim only after it took the deposit off its list.
    func testABalanceReadBesideADepositGoneFromTheListWaitsForOneSync() async {
        (sdk.balanceSats, sdk.deposits) = (100, [deposit(sats: 9000)])
        await spark.onSdkEvent(.synced)
        // Spark doesn't list it yet, so it can't be gone from the list, however often that is read. Sending it asks for a sync.
        spark.onDepositBroadcast(txid: "sent", amountSats: 5000)
        await waitForSyncs(1)
        await spark.refreshState()
        await spark.refreshState()
        XCTAssertFalse(spark.isBalanceFromBeforeAway)

        sdk.deposits = []
        await spark.refreshState()
        XCTAssertTrue(spark.isBalanceFromBeforeAway, "A balance without the deposit's money counts")
        await waitForSyncs(2)

        (sdk.balanceSats, sdk.lastSyncedAt) = (9100, sdk.syncAskedAt)
        await spark.onSdkEvent(.synced)
        await spark.refreshState()
        XCTAssertFalse(spark.isBalanceFromBeforeAway)
        XCTAssertEqual(sdk.syncsAsked, 2)
    }

    func testGoingAwayAndComingBackInTheSecondOfAClaimKeepTheClaimsSecond() async {
        await nextSecond()
        sdk.lastSyncedAt = now()
        await spark.onSdkEvent(.claimedDeposits(claimedDeposits: []))

        spark.appEnteredBackground()
        await spark.onSdkEvent(.synced)
        XCTAssertTrue(spark.isBalanceFromBeforeAway)

        spark.appReturnedFromBackground()
        await spark.onSdkEvent(.synced)
        XCTAssertTrue(spark.isBalanceFromBeforeAway)
    }

    func testAnEarlyClaimThatReturnsAfterAWipeLeavesTheNextWalletAlone() async throws {
        sdk.holdsClaim = true
        let offer = SparkClaimOffer(
            txid: "txid", vout: 0,
            kind: .choice(earlyFeeSats: 1, earlyConfirmations: 1, standardFeeSats: 1, standardConfirmations: 3)
        )
        let claim = Task { try await spark.claimEarly(offer, ceilingSats: 1) }
        await sdk.waitUntilHeld()

        let next = BalanceSdk()
        spark.sdk = next
        sdk.release()
        _ = try await claim.value
        // Time for a sync to be asked, if one were.
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(spark.isBalanceFromBeforeAway)
        XCTAssertEqual(next.syncsAsked, 0)
    }

    func testAWipeWhilePaymentsAreWrittenAgainKeepsTheRestOutOfActivity() async throws {
        let hashes = freshHashes()
        // Written before Spark knew their fees, so the next read writes them again.
        for hash in hashes {
            await spark.onSdkEvent(.paymentPending(payment: sent(hash, fees: 0)))
        }
        sdk.payments = hashes.map { sent($0, fees: 2) }

        try await wipe(whileWriting: hashes[0], of: hashes) { await self.spark.refreshState() }

        let row = try await CoreService.shared.activity.getActivity(id: hashes[1])
        XCTAssertNil(row, "A payment of the wiped wallet was written")
    }

    func testAWipeDuringTheFirstActivitySyncLeavesTheNextWalletItsOwn() async throws {
        let (node, expired) = (self.node, self.node.railSendExpired)
        addTeardownBlock { node.railSendExpired = expired }
        let (hashes, nextHashes) = (freshHashes(), freshHashes())
        sdk.payments = hashes.map { sent($0, fees: 2) }

        try await wipe(whileWriting: hashes[0], of: hashes) { await self.spark.start(walletIndex: self.spark.walletIndex) }

        let row = try await CoreService.shared.activity.getActivity(id: hashes[1])
        XCTAssertNil(row, "A payment of the wiped wallet was written")

        let next = BalanceSdk()
        next.payments = nextHashes.map { sent($0, fees: 2) }
        spark.sdk = next
        await spark.start(walletIndex: spark.walletIndex)
        for hash in nextHashes {
            let own = try await CoreService.shared.activity.getActivity(id: hash)
            XCTAssertNotNil(own, "The next wallet's first sync was skipped")
        }
    }

    func testAPaymentOfAWalletWipedWhileItWasSavedIsNotReportedAsPaid() async throws {
        let hashes = freshHashes()
        let paid = sent(hashes[0], fees: 2)

        try await wipe(whileWriting: hashes[0], of: hashes) { await self.spark.onSdkEvent(.paymentSucceeded(payment: paid)) }

        XCTAssertFalse(node.wasReportedPaid(paymentHash: hashes[0]), "The next wallet would read its payment as paid")
        await spark.onSdkEvent(.paymentSucceeded(payment: sent(hashes[1], fees: 2)))
        XCTAssertTrue(node.wasReportedPaid(paymentHash: hashes[1]))
    }

    func testAnEventOfAListenerFromBeforeAWipeIsNotReportedAsPaid() async throws {
        let hash = freshHashes()[0]
        let listener = spark.eventHandler()
        try await spark.wipe(walletIndex: 97)

        await listener(.paymentSucceeded(payment: sent(hash, fees: 2)))

        XCTAssertFalse(node.wasReportedPaid(paymentHash: hash), "The next wallet would read its payment as paid")
    }

    /// Spark can't tell how it ended before it synced, and the node never ran.
    func testASparkSyncGivesBackTheAmountOfAQuickPaySparkListsAsFailed() async throws {
        let (hash, ledger) = (freshHashes()[0], QuickPaySpendStore.shared)
        defaults.removeObject(forKey: QuickPaySpendStore.ledgerDefaultsKey)
        node.channelFreeRail = spark
        node.forgetLdkAttempts()
        let record = try ledger.reserveBound(
            paymentHash: hash, amountSats: 1, enabled: true, thresholdUsd: 5, multiplier: 5,
            rates: QuickPaySpendRates(satsToUsdCents: { Int64($0) }, usdToSats: { UInt64($0 * 100) })
        )
        XCTAssertNotNil(record)
        ledger.markSubmitted(invoicePaymentHash: hash, paymentId: hash)
        sdk.payments = [sent(hash, fees: 2, status: .failed)]

        await spark.onSdkEvent(.synced)

        await eventually("the payment ends") { ledger.record(matching: hash) == nil }
        XCTAssertEqual(ledger.spentCentsToday(), 0)
    }

    /// Two payments of this run only, as the activity store outlives it.
    private func freshHashes() -> [String] {
        let hashes = (0 ..< 2).map { _ in (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased() }
        addTeardownBlock {
            for hash in hashes {
                _ = try? await CoreService.shared.activity.delete(id: hash)
            }
        }
        return hashes
    }

    /// Wipes the wallet and empties its activity while `read` writes the payment `held`, which goes on only after that.
    /// The app's own service is held: the tests have a copy of it, which `SparkManager` does not write with.
    private func wipe(whileWriting held: String, of hashes: [String], _ read: @escaping @MainActor () async -> Void) async throws {
        let previous = Bitkit.ActivityService.swapHoldActivity
        defer { Bitkit.ActivityService.swapHoldActivity = previous }
        let (writing, goOn) = (expectation(description: "The payment is being written"), DispatchSemaphore(value: 0))
        Bitkit.ActivityService.swapHoldActivity = { row in
            if row.id == held {
                writing.fulfill()
                XCTAssertEqual(goOn.wait(timeout: .now() + 10), .success, "The write went on before the wipe was over")
            }
            return nil
        }
        let reading = Task { await read() }
        await fulfillment(of: [writing], timeout: 10)
        try await spark.wipe(walletIndex: 97)
        for hash in hashes {
            _ = try? await CoreService.shared.activity.delete(id: hash)
        }
        goOn.signal()
        await reading.value
    }

    private func sent(_ hash: String, fees: U128, status: BreezSdkSpark.PaymentStatus? = nil) -> Payment {
        Payment(
            id: hash, paymentType: .send, status: status ?? (fees == 0 ? .pending : .completed), amount: 1000, fees: fees, timestamp: 100,
            method: .lightning,
            details: .lightning(
                description: nil, invoice: "lnbcrt1", destinationPubkey: "02",
                htlcDetails: SparkHtlcDetails(paymentHash: hash, preimage: nil, expiryTime: 0, status: .waitingForPreimage),
                lnurlPayInfo: nil, lnurlWithdrawInfo: nil, lnurlReceiveMetadata: nil, conversionInfo: nil
            ),
            conversionDetails: nil
        )
    }

    private func deposit(sats: UInt64) -> DepositInfo {
        DepositInfo(
            txid: "deposit", vout: 0, amountSats: sats, isMature: true,
            refundTx: nil, refundTxId: nil, refundState: nil, claimError: nil, instantClaimStatus: nil, maxClaimFee: nil
        )
    }

    private func waitForSyncs(_ count: Int, line: UInt = #line) async {
        for _ in 0 ..< 500 where sdk.syncsAsked < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sdk.syncsAsked, count, line: line)
    }

    private func nextSecond() async {
        let second = now()
        while now() == second {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func now() -> UInt64 {
        UInt64(Date().timeIntervalSince1970)
    }

    // MARK: Totals

    func testATopUpAndAPaymentShowBeforeTheNodeRuns() async throws {
        for channels in [0, 20000] {
            leave(channels: channels, spark: 1978)
            let wallet = try openWallet()

            sdk.balanceSats = 9978
            await spark.onSdkEvent(.synced)
            await assertShows(wallet, spending: channels + 9978)

            sdk.balanceSats = 8470
            await spark.refreshState()
            await assertShows(wallet, spending: channels + 8470)

            try? await spark.wipe(walletIndex: 97)
            spark.sdk = sdk
        }
    }

    func testAChangeCountsOnceHoweverOftenItIsReadAndWhereverTheAppStopped() async throws {
        leave(channels: 20000, spark: 1978)
        let wallet = try openWallet()
        sdk.balanceSats = 9978
        await spark.onSdkEvent(.synced)
        await assertShows(wallet, spending: 29978)
        await assertStays(wallet, spending: 29978)

        try await assertStays(openWallet(), spending: 29978)

        // Stopped between two writes: one of the totals is the new one, the other the old.
        for (total, lightning) in [(51978 + 20000, 29978), (79978, 21978), (0, 0)] {
            defaults.set(lightning, forKey: "totalLightningSats")
            defaults.set(total, forKey: "totalBalanceSats")
            try await assertStays(openWallet(), spending: 29978)
        }
    }

    /// The node reports 8,000 sats less in Savings, on their way to Spending, and the app stops at any write of that update.
    func testADepositCountsOnceWhereverTheAppStoppedInTheNodesUpdate() async throws {
        leave(channels: 0, spark: 1978)
        let wallet = try openWallet()
        wallet.nodeLifecycleState = .running
        sdk.balanceSats = 1978
        await spark.onSdkEvent(.synced)
        await assertStays(wallet, spending: 1978)

        nodeReports(savings: 42000)
        let stops = StoredValues(of: ["totalOnchainSats", "totalLightningSats", "totalBalanceSats"])
        await wallet.updateBalanceState()
        stops.stop()
        XCTAssertEqual(wallet.totalBalanceSats, 43978)
        XCTAssertGreaterThan(stops.domains.count, 1)
        node.setCachedBalancesForTesting(nil)

        sdk.balanceSats = 9978
        await spark.refreshState()
        for domain in stops.domains {
            try defaults.setPersistentDomain(domain, forName: XCTUnwrap(Bundle.main.bundleIdentifier))
            let reopened = try openWallet()
            await reopened.updateBalanceState()
            XCTAssertEqual(reopened.totalLightningSats, 9978)
            XCTAssertEqual(reopened.totalBalanceSats, 51978)
        }
    }

    func testADepositOnItsWayToSpendingCountsInTheWholeBalanceOnly() async throws {
        leave(channels: 0, spark: 1978)
        let wallet = try openWallet()
        sdk.balanceSats = 1978
        sdk.deposits = [DepositInfo(
            txid: "deposit", vout: 0, amountSats: 8000, isMature: false,
            refundTx: nil, refundTxId: nil, refundState: nil, claimError: nil, instantClaimStatus: nil, maxClaimFee: nil
        )]
        await spark.onSdkEvent(.synced)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalLightningSats, 1978)
        XCTAssertEqual(wallet.totalBalanceSats, 59978)

        (sdk.balanceSats, sdk.deposits) = (9978, [])
        await spark.refreshState()
        await assertShows(wallet, spending: 9978)
    }

    /// The node hasn't reported in this launch.
    func testADepositOnItsWayShowsBeforeTheNodeFirstReports() async throws {
        leave(channels: 0, spark: 1978)
        // A transfer to Spending that the node still had on its way.
        defaults.set([0, 50000, 3000], forKey: WalletViewModel.satsWithoutSparkKey)
        let wallet = try openWallet()
        sdk.balanceSats = 1978
        sdk.deposits = [DepositInfo(
            txid: "deposit", vout: 0, amountSats: 8000, isMature: false,
            refundTx: nil, refundTxId: nil, refundState: nil, claimError: nil, instantClaimStatus: nil, maxClaimFee: nil
        )]
        await spark.onSdkEvent(.synced)
        await wallet.updateBalanceState()

        XCTAssertEqual(wallet.balanceInTransferToSpending, 11000)
    }

    /// An update waits for the node, and a payment's own is shared with those sent meanwhile.
    func testAChangeShowsWhileAnEarlierUpdateStillWaits() async throws {
        leave(channels: 0, spark: 9978)
        let held = try HeldTransferService(storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node)
        transfers = held
        let wallet = try openWallet()
        sdk.balanceSats = 9978
        await spark.onSdkEvent(.synced)
        held.holds = true
        let earlier = Task { await wallet.updateBalanceState() }
        await held.waitUntilHeld()

        sdk.balanceSats = 8470
        await spark.refreshState()
        await assertShows(wallet, spending: 8470)

        held.release()
        await earlier.value
        await assertShows(wallet, spending: 8470)
    }

    /// Spark can read its balance before it listed its payments, and read the same one after.
    func testTheBalanceShowsOnceSparkListedItsPaymentsEvenWhereItReadsTheSame() async throws {
        leave(channels: 0, spark: 9978)
        let wallet = try openWallet()
        sdk.balanceSats = 1978
        await spark.refreshState()
        await assertStays(wallet, spending: 9978)

        await spark.onSdkEvent(.synced)
        await assertShows(wallet, spending: 1978)
    }

    func testTheTotalsWaitForTheNodeWhereSparksPartIsUnknown() async throws {
        leave(channels: 0, spark: 1978, isKnown: false)
        let wallet = try openWallet()
        sdk.balanceSats = 9978
        await spark.onSdkEvent(.synced)
        await assertStays(wallet, spending: 1978)
    }

    func testTheTotalsWaitForTheNodeDuringAnExitAndAfterIt() async throws {
        leave(channels: 0, spark: 9978)
        let wallet = try openWallet()
        isExiting = true
        sdk.balanceSats = 0
        await spark.onSdkEvent(.synced)
        await assertStays(wallet, spending: 9978)

        // The exit brought it to Savings, which only the node tells.
        isExiting = false
        await assertStays(wallet, spending: 9978)
    }

    /// The stopped node's last report is from before the exit ended, or was cancelled with its funding still to come back.
    func testAnExitThatEndsWhileTheNodeIsStoppedKeepsTheLastTotalUntilTheNodeReports() async throws {
        let walletIndex = 9993
        let store = SparkExitStore(walletIndex: walletIndex)
        defer { try? store.deleteWithCopies() }
        // It lets go of its last leaf as nobody paid that one's fee.
        var ending = SparkExitFixtures.record()
        ending.adopt(SparkExitFixtures.recovery([SparkExitFixtures.tx("n1", status: .confirmed(blockHeight: 990))]), at: .distantPast)
        (ending.phase, ending.waitingLeafIds, ending.retrySince) = (.needsFunding(requiredSats: 3136), ["leaf-2"], 1000)
        for (record, isCancelled) in [(ending, false), (SparkExitFixtures.record(), true)] {
            let chain = FakeSparkExitChain()
            chain.tip = 1000 + SparkExitDriver.releaseBlocks
            if isCancelled {
                chain.utxosByAddress["bcrt1qfunding"] = [SparkExitFixtures.utxo("late", value: 5000, confirmed: false)]
            }
            try store.save(record)
            let exit = SparkExitManager(
                walletIndex: walletIndex, chain: chain, attempts: OnchainSendAttemptService(store: MemoryAttemptStore())
            )
            let wallet = try openWallet()
            wallet.isSparkExiting = { exit.isExiting }
            nodeReports(savings: 50000)
            sdk.balanceSats = 9978
            await spark.onSdkEvent(.synced)
            await assertShows(wallet, spending: 9978)
            exit.load(walletIndex: walletIndex)
            XCTAssertTrue(exit.isExiting)

            if isCancelled {
                await exit.cancel()
            } else {
                await exit.tick()
                sdk.balanceSats = 0
                await spark.refreshState()
            }

            XCTAssertEqual(exit.record?.isActive, false)
            await assertStays(wallet, spending: 9978)
            XCTAssertNil(defaults.object(forKey: WalletViewModel.satsWithoutSparkKey))
        }
    }

    /// What the node reported can still hold what the exit was to bring to Savings.
    func testAnUpdateFromBeforeAnExitWasCancelledDoesNotTellWhatIsNotSparks() async throws {
        leave(channels: 0, spark: 9978)
        let held = try HeldTransferService(storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node)
        transfers = held
        let wallet = try openWallet()
        wallet.nodeLifecycleState = .running
        sdk.balanceSats = 9978
        await spark.onSdkEvent(.synced)
        await assertStays(wallet, spending: 9978)

        nodeReports(savings: 50000)
        (isExiting, held.holds) = (true, true)
        let update = Task { await wallet.updateBalanceState() }
        await held.waitUntilHeld()
        isExiting = false
        held.release()
        await update.value
        node.setCachedBalancesForTesting(nil)

        wallet.nodeLifecycleState = .stopped
        sdk.balanceSats = 8470
        await spark.refreshState()
        await assertStays(wallet, spending: 9978)
    }

    /// An exit that started after the update and is cancelled before it ends can still be counted in the node's report, also
    /// where only its transfer is left.
    func testAReportThatCountsAnExitDoesNotTellWhatIsNotSparks() async throws {
        leave(channels: 0, spark: 9978)
        let storage = try Bitkit.TransferStorage(defaults: makeIsolatedDefaults())
        let service = Bitkit.TransferService(storage: storage, lightningService: node)
        let id = try await service.createTransfer(type: .sparkExit, amountSats: 8000)
        let held = HeldTransferService(storage: storage, lightningService: node)
        transfers = held
        let wallet = try openWallet()
        wallet.nodeLifecycleState = .running
        sdk.balanceSats = 9978
        await spark.onSdkEvent(.synced)
        nodeReports(savings: 50000)

        for (sats, countsExit): (UInt64?, Bool) in [(8000, true), (nil, true), (0, false)] {
            wallet.sparkExitInTransfer = { sats.map { (id, $0) } }

            await wallet.updateBalanceState()

            let isUnknown = defaults.object(forKey: WalletViewModel.satsWithoutSparkKey) == nil
            XCTAssertEqual(isUnknown, countsExit, "\(String(describing: sats))")
        }
    }

    /// The transfer refreshes the balance at its end, as the app has it do, and the stopped node left its last report. A node that runs
    /// meanwhile can report before it hears of the money.
    func testAWithdrawalKeepsTheLastTotalUntilTheNodeReports() async throws {
        let wallet = try openWallet()
        nodeReports(savings: 500)
        sdk.balanceSats = 40000
        await spark.onSdkEvent(.synced)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalBalanceSats, 40500)
        let service = try Bitkit.TransferService(storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node)
        let transfer = TransferViewModel(transferService: service, sheetViewModel: SheetViewModel()) { await wallet.updateBalanceState() }
        transfer.sparkReadsSavingsChain = { true }
        transfer.sparkBalanceSats = { 40000 }
        transfer.priceSparkWithdrawal = { _ in 1470 }
        let kept = ["totalBalanceSats", "totalLightningSats", WalletViewModel.satsWithoutSparkKey, "lastSparkMove", "sparkMoveBeforeBalances"]
        var keptMeanwhile: [Any?] = []
        sdk.onSend = { [unowned self] in
            sdk.balanceSats = 0
            await spark.refreshState()
            await readNode(isRunning: true, savings: 0)
            await wallet.updateBalanceState()
            keptMeanwhile = kept.map { self.defaults.object(forKey: $0) }
            // A deposit confirms meanwhile.
            await readNode(isRunning: true, savings: 5000)
            wallet.syncState()
        }
        transfer.loadSparkWithdrawFee(balanceSats: 40000, savingsAddress: "bcrt1q-savings")
        for _ in 0 ..< 200 where transfer.sparkWithdrawFeeSats == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await transfer.confirmSavingsSwipe(channels: [], withdrawsSpark: true)

        // Spark is asked for a new quote first. Until that comes, if it does, no money moves and the node's reports count.
        sdk.holdsQuote = true
        let closing = Task { try await transfer.closeSelectedChannels() }
        await sdk.waitUntilHeld()
        await readNode(isRunning: true, savings: 0)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalBalanceSats, 40000)
        sdk.release()

        _ = try await closing.value
        await wallet.updateBalanceState()

        XCTAssertNil(transfer.sparkWithdrawError)
        XCTAssertEqual(wallet.totalBalanceSats, 40000)
        XCTAssertNil(defaults.object(forKey: WalletViewModel.satsWithoutSparkKey))
        XCTAssertEqual(wallet.spendableOnchainBalanceSats, 5000, "Only the total waits for the next report")

        await readNode(isRunning: false, savings: 0)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalBalanceSats, 40000, "a node that doesn't run answers with what it knew before")
        XCTAssertNil(defaults.object(forKey: WalletViewModel.satsWithoutSparkKey))

        await assertCountsFromTheSecondSync(wallet, savings: 38530, last: 40000, first: 100)
        XCTAssertEqual(wallet.totalBalanceSats, 38530)
        XCTAssertEqual(wallet.totalLightningSats, 0)
        XCTAssertEqual(defaults.array(forKey: WalletViewModel.satsWithoutSparkKey) as? [Int], [0, 38530, 0])

        // The app stopped during the withdrawal instead, and the node doesn't start the next time.
        for (key, value) in zip(kept, keptMeanwhile) {
            defaults.set(value, forKey: key)
        }
        let reopened = try openWallet()
        await readNode(isRunning: false, savings: 0)
        await reopened.updateBalanceState()
        XCTAssertEqual(reopened.totalBalanceSats, 40000)
        await assertCountsFromTheSecondSync(reopened, savings: 38530, last: 40000, first: 200, "reopened")
        XCTAssertEqual(reopened.totalBalanceSats, 38530)
    }

    /// The height is kept once, as the channel closes.
    func testAChannelThatClosesDuringAWithdrawalKeepsWhenItsMoneyCanBeClaimed() async throws {
        transfers = try HeldTransferService(storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node)
        let wallet = try openWallet()
        nodeReports(savings: 0)
        WalletViewModel.sparkMoveBegins()
        await readNode(isRunning: true, savings: 0, claims: [.claimableAwaitingConfirmations(
            channelId: "closed", counterpartyNodeId: "02", amountSatoshis: 1000, confirmationHeight: 900, source: .counterpartyForceClosed
        )])

        await wallet.refreshAfterChannelClosed(channelId: "closed", reason: .commitmentTxConfirmed)
        WalletViewModel.sparkMoveEnds()

        XCTAssertEqual(wallet.forceCloseClaimableAtHeight, 900)
    }

    /// What the node reported besides Spark's balance doesn't go with it once a withdrawal is sent, however that ends.
    func testAWithdrawalForgetsWhatTheBalanceHoldsBesidesSpark() async {
        let key = WalletViewModel.satsWithoutSparkKey
        for isSent in [true, false] {
            sdk.balanceSats = 40000
            await spark.onSdkEvent(.synced)
            var sends = 0
            sdk.onSend = { [unowned self] in
                sends += 1
                XCTAssertNil(defaults.object(forKey: key), "As it is sent")
                // The node reports while the withdrawal runs.
                defaults.set([0, 0, 0], forKey: key)
                if !isSent {
                    throw URLError(.timedOut)
                }
            }
            defaults.set([0, 0, 0], forKey: key)

            try? await spark.withdrawAll(to: "bcrt1q-savings", maxFeeSats: 1470)

            XCTAssertEqual(sends, 1, "Sent: \(isSent)")
            XCTAssertNil(defaults.object(forKey: key), "Sent: \(isSent)")
        }
    }

    func testAWithdrawalIsSentByTheWalletThatQuotedIt() async throws {
        sdk.balanceSats = 40000
        await spark.onSdkEvent(.synced)
        var senders: [String] = []
        sdk.onSend = { senders.append("quoted") }
        let next = BalanceSdk()
        next.onSend = { senders.append("opened during the quote") }
        sdk.onQuote = { [unowned self] in spark.sdk = next }

        try await spark.withdrawAll(to: "bcrt1q-savings", maxFeeSats: 1470)

        XCTAssertTrue(spark.sdk === next)
        XCTAssertEqual(senders, ["quoted"])
    }

    func testAWithdrawalsQuoteIsKeptOnlyForTheWalletThatGaveIt() async throws {
        sdk.balanceSats = 40000
        sdk.quoteExpiresAt = .max
        await spark.onSdkEvent(.synced)
        for _ in 0 ..< 2 {
            _ = try await spark.withdrawAllFeeSats(to: "bcrt1q-savings")
        }
        XCTAssertEqual(sdk.quotes, 1, "It still holds")

        let next = BalanceSdk()
        spark.sdk = next
        _ = try await spark.withdrawAllFeeSats(to: "bcrt1q-savings")

        XCTAssertEqual(next.quotes, 1)
    }

    /// The reads of the node take turns, but each task that asked goes on by itself.
    func testAReportFromBeforeOrDuringATransferThatArrivesLastLeavesTheTotal() async throws {
        let wallet = try openWallet()
        await spark.onSdkEvent(.synced)
        for isFromBefore in [false, true] {
            // Before it, the node hadn't started yet and answered with what it knew.
            let transferring = SetUpNode(isRunning: !isFromBefore, savings: 0)
            transferring.holds = true
            node.setNodeForTesting(transferring)
            if !isFromBefore {
                WalletViewModel.sparkMoveBegins()
            }
            let refresh = Task { await node.refreshCache() }
            await fulfillment(of: [transferring.isHeld], timeout: 5)

            if isFromBefore {
                WalletViewModel.sparkMoveBegins()
            }
            WalletViewModel.sparkMoveEnds()
            transferring.savings = 38530
            nodeReports(savings: 38530)
            transferring.release.signal()
            await refresh.value
            node.setNodeForTesting(nil)

            await wallet.updateBalanceState()
            XCTAssertEqual(wallet.totalBalanceSats, 38530, "From before: \(isFromBefore)")

            WalletViewModel.sparkMoveBegins()
            WalletViewModel.sparkMoveEnds()
            await assertCountsFromTheSecondSync(wallet, savings: 30000, last: 38530, first: 100)
            XCTAssertEqual(wallet.totalBalanceSats, 30000, "What the node reports after the next transfer counts")
        }

        // The node was read again during the next transfer, but not since.
        let earlier = SetUpNode(isRunning: true, savings: 30000)
        earlier.holds = true
        node.setNodeForTesting(earlier)
        let refresh = Task { await node.refreshCache() }
        await fulfillment(of: [earlier.isHeld], timeout: 5)
        WalletViewModel.sparkMoveBegins()
        nodeReports(savings: 20000)
        WalletViewModel.sparkMoveEnds()
        earlier.release.signal()
        await refresh.value
        node.setNodeForTesting(nil)

        await wallet.updateBalanceState()
        XCTAssertEqual(node.balances?.spendableOnchainBalanceSats, 20000, "Savings goes by the later of the two")
        XCTAssertEqual(wallet.totalBalanceSats, 30000, "The total waits for the next report")
    }

    /// Savings held the 8,000 sats when the node was read, and Spark lists them as a deposit once the update goes on.
    func testAReportReadBeforeAFundingOfSparkDoesNotCountItTwice() async throws {
        leave(channels: 0, spark: 0)
        let held = try HeldTransferService(storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node)
        transfers = held
        let wallet = try openWallet()
        wallet.nodeLifecycleState = .running
        await spark.onSdkEvent(.synced)
        nodeReports(savings: 50000)
        await assertStays(wallet, spending: 0)
        held.holds = true
        let update = Task { await wallet.updateBalanceState() }
        await held.waitUntilHeld()

        WalletViewModel.forgetSatsWithoutSpark()
        sdk.deposits = [DepositInfo(
            txid: "deposit", vout: 0, amountSats: 8000, isMature: false,
            refundTx: nil, refundTxId: nil, refundState: nil, claimError: nil, instantClaimStatus: nil, maxClaimFee: nil
        )]
        await spark.refreshState()
        WalletViewModel.forgetSatsWithoutSpark()
        held.release()
        await update.value
        await assertStays(wallet, spending: 0)
        XCTAssertEqual(wallet.balanceInTransferToSpending, 0)
        XCTAssertNil(defaults.object(forKey: WalletViewModel.satsWithoutSparkKey))

        nodeReports(savings: 41500)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalBalanceSats, 49500)
        XCTAssertEqual(wallet.balanceInTransferToSpending, 8000)

        // Another funding goes out, off the main actor, once the update found its report current: it asks about the exit
        // as it begins, and again before it stores what isn't Spark's.
        var asked = 0
        wallet.isSparkExiting = {
            asked += 1
            if asked == 2 {
                WalletViewModel.forgetSatsWithoutSpark()
            }
            return false
        }
        nodeReports(savings: 45000)
        await wallet.updateBalanceState()
        XCTAssertEqual(asked, 2)
        XCTAssertNil(defaults.object(forKey: WalletViewModel.satsWithoutSparkKey), "A report from before the funding was stored again")
        XCTAssertEqual(wallet.totalBalanceSats, 49500, "Nor does it show")
        nodeReports(savings: 45000)
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalBalanceSats, 53000)
    }

    /// The node answers with what it knew in an earlier launch, and that launch kept whether money moved since the node ran.
    /// What isn't Spark's is unknown in both cases, as in a wallet that never stored it.
    func testANodeThatDoesNotStartShowsItsBalanceUnlessMoneyMovedSinceItLastRan() async throws {
        for (move, sats, shown): (String?, UInt64, Int) in [(nil, 30000, 30000), ("withdrawal", 0, 40000)] {
            leave(channels: 0, spark: 40000, isKnown: false)
            defaults.removeObject(forKey: "lastSparkMove")
            node.setCachedBalancesForTesting(nil)
            defaults.set(move, forKey: "lastSparkMove")
            let wallet = try openWallet()
            sdk.balanceSats = sats
            await spark.onSdkEvent(.synced)

            await readNode(isRunning: false, savings: 50000)
            await assertStays(wallet, spending: shown)

            for syncedAt: UInt64 in 1 ... 3 {
                await readNode(isRunning: true, savings: 50000, syncedAt: syncedAt)
                await assertStays(wallet, spending: syncedAt == 3 ? Int(sats) : shown)
            }
            XCTAssertEqual(defaults.string(forKey: "sparkMoveBeforeBalances"), move, "The next launch would wait for the node again")
        }
    }

    /// Its last report tells what isn't Spark's, also after a transfer once the node has reported since.
    func testAPaymentShowsBesideTheLastReportOfAStoppedNode() async throws {
        let wallet = try openWallet()
        for isAfterATransfer in [false, true] {
            if isAfterATransfer {
                WalletViewModel.forgetSatsWithoutSpark()
            }
            nodeReports(savings: 50000)
            for sats in [1978, 9978, 8470] {
                sdk.balanceSats = UInt64(sats)
                await spark.onSdkEvent(.synced)
                await assertShows(wallet, spending: sats)
                await assertStays(wallet, spending: sats)
            }
        }
    }

    func testARunningNodesTotalsAreLeftToItsOwnUpdate() async throws {
        leave(channels: 0, spark: 1978)
        let wallet = try openWallet()
        wallet.nodeLifecycleState = .running
        sdk.balanceSats = 9978
        await spark.onSdkEvent(.synced)
        await assertStays(wallet, spending: 1978)
    }

    func testAnUpdateFromTheNodeKeepsWhatIsNotSparks() async throws {
        leave(channels: 0, spark: 0, isKnown: false)
        let wallet = try openWallet()
        wallet.nodeLifecycleState = .running
        sdk.balanceSats = 1978
        await spark.onSdkEvent(.synced)
        nodeReports(savings: 50000, channels: 20000)
        await wallet.updateBalanceState()
        await assertShows(wallet, spending: 21978)
        node.setCachedBalancesForTesting(nil)

        let restarted = try openWallet()
        sdk.balanceSats = 9978
        await spark.refreshState()
        await assertShows(restarted, spending: 29978)
    }

    func testAnUpdateThatFailsAfterAWipeLeavesTheChannelLimitUnknown() async throws {
        let held = try HeldTransferService(storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node)
        transfers = held
        let wallet = try openWallet()
        held.holds = true
        let update = Task { await wallet.updateBalanceState() }
        await held.waitUntilHeld()
        // The wipe's change of Spark would start a later update, which writes the limit itself.
        spark.onStateChanged = nil

        // There is no node, so the update fails once it goes on.
        try await wallet.wipe()
        held.release()
        await update.value

        XCTAssertEqual(defaults.integer(forKey: "maxSendChannelSats"), -1)
    }

    // MARK: Question for more than half

    private func asks(_ wallet: WalletViewModel, sats: UInt64, fromSavings: Bool = false) -> Bool {
        let app = AppViewModel()
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "lnbcrt1", paymentHash: Data(), amountSatoshis: sats, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1q-shop", amountSatoshis: sats, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = fromSavings ? .onchain : .lightning
        return SendConfirmationView.amountWarnings(
            app: app, wallet: wallet, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()), hardwareBalanceSats: nil,
            transactionFee: 0, warnsOver100: false
        ) == [.balance]
    }

    /// Spark alone pays from a wallet without channels whose node listed its payments once.
    private func sparkPaysAlone(channelCount: Int = 0) {
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        node.channelFreeRail = spark
        node.storedChannelCount = { channelCount }
        node.railAttemptsStore.set(1, forKey: "ldkAttemptedPaymentHashesListedAt")
    }

    /// The stored total can't follow here, so only what Spark holds now tells.
    func testAPaymentBySparkIsComparedWithWhatSparkHoldsNow() async throws {
        sparkPaysAlone()
        leave(channels: 0, spark: 1978, isKnown: false)
        let wallet = try openWallet()

        sdk.balanceSats = 9978
        await spark.onSdkEvent(.synced)
        XCTAssertFalse(asks(wallet, sats: 1500), "After a top-up")
        XCTAssertFalse(asks(wallet, sats: 4989), "Half")
        XCTAssertTrue(asks(wallet, sats: 4990), "More than half")

        leave(channels: 0, spark: 9978, isKnown: false)
        sdk.balanceSats = 1978
        await spark.refreshState()
        XCTAssertTrue(asks(wallet, sats: 1500), "After a payment")
        XCTAssertFalse(asks(wallet, sats: 989), "Half")
    }

    func testAnyOtherPaymentIsComparedWithTheWholeOfSpending() async throws {
        sparkPaysAlone(channelCount: 1)
        leave(channels: 20000, spark: 1978)
        let wallet = try openWallet()
        sdk.balanceSats = 9978
        await spark.onSdkEvent(.synced)
        await assertShows(wallet, spending: 29978)
        XCTAssertFalse(asks(wallet, sats: 9000), "The channels count too")
        XCTAssertTrue(asks(wallet, sats: 14990))

        sparkPaysAlone()
        wallet.nodeLifecycleState = .running
        XCTAssertFalse(asks(wallet, sats: 9000), "The node runs")
    }

    /// The shown total waits for the node after a transfer. The question doesn't, whichever side the money left.
    func testAPaymentAfterATransferIsComparedWithWhatItsSideHoldsNow() async throws {
        sparkPaysAlone(channelCount: 1)
        let wallet = try openWallet()
        nodeReports(savings: 50000, channels: 10000)
        sdk.balanceSats = 40000
        await spark.onSdkEvent(.synced)
        await wallet.updateBalanceState()
        await assertShows(wallet, spending: 50000)

        WalletViewModel.forgetSatsWithoutSpark()
        sdk.balanceSats = 2000
        await spark.refreshState()
        await assertStays(wallet, spending: 50000)
        XCTAssertFalse(asks(wallet, sats: 6000), "Half of Spending")
        XCTAssertTrue(asks(wallet, sats: 6001), "More than half of Spending")

        nodeReports(savings: 50000, channels: 10000)
        await wallet.updateBalanceState()
        await assertShows(wallet, spending: 12000)
        WalletViewModel.forgetSatsWithoutSpark()
        await readNode(isRunning: true, savings: 10000, syncedAt: 1)
        wallet.syncState()
        await assertStays(wallet, spending: 12000)
        XCTAssertFalse(asks(wallet, sats: 5000, fromSavings: true), "Half of Savings")
        XCTAssertTrue(asks(wallet, sats: 5001, fromSavings: true), "More than half of Savings")
    }

    /// A funding of Spark updates the balance before the wallet's state syncs, so what could be sent before it is still stored.
    func testAPaymentFromSavingsIsComparedWithOneReadOfTheNode() async throws {
        let wallet = try openWallet()
        nodeReports(savings: 50000)
        wallet.syncState()
        await wallet.updateBalanceState()
        XCTAssertFalse(asks(wallet, sats: 25000, fromSavings: true), "Half of Savings before the funding")

        WalletViewModel.forgetSatsWithoutSpark()
        await readNode(isRunning: true, savings: 10000, syncedAt: 1)
        await wallet.updateBalanceState()

        XCTAssertEqual(wallet.spendableOnchainBalanceSats, 50000, "What was stored before the funding")
        XCTAssertFalse(asks(wallet, sats: 5000, fromSavings: true), "Half of Savings")
        XCTAssertTrue(asks(wallet, sats: 5001, fromSavings: true), "More than half of Savings")
    }

    /// Updates run beside each other, and one that read the node first can end last.
    func testAnUpdateOfAnEarlierReadThatEndsLastLeavesTheLaterOne() async throws {
        let held = try TransferServiceHoldingAnUpdate(
            storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node
        )
        transfers = held
        let wallet = try openWallet()
        nodeReports(savings: 50000)
        held.holdNext()
        let earlier = Task { await wallet.updateBalanceState() }
        await fulfillment(of: [held.isHeld], timeout: 5)

        nodeReports(savings: 10000)
        await wallet.updateBalanceState()
        held.release.signal()
        await earlier.value

        XCTAssertTrue(asks(wallet, sats: 6000, fromSavings: true), "More than half of Savings")
        XCTAssertEqual(wallet.totalOnchainSats, 10000)

        nodeReports(savings: 20000)
        await wallet.updateBalanceState()
        XCTAssertFalse(asks(wallet, sats: 6000, fromSavings: true), "A later read counts")
    }

    /// With a sweep on its way the balances are read anew with the outputs, so an update that began first can have the latest ones.
    func testAnUpdateThatBeganFirstCountsWhenItReadTheBalancesAgainAfterTheOther() async throws {
        let held = try TransferServiceHoldingAnUpdate(
            storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node
        )
        held.sweep = sweep(sats: 0)
        transfers = held
        let wallet = try openWallet()
        let read = SetUpNode(isRunning: true, savings: 50000)
        node.setNodeForTesting(read)
        defer { node.setNodeForTesting(nil) }
        held.holdNext()
        let first = Task { await wallet.updateBalanceState() }
        await fulfillment(of: [held.isHeld], timeout: 5)

        await wallet.updateBalanceState()
        XCTAssertFalse(asks(wallet, sats: 6000, fromSavings: true), "Less than half of Savings")
        read.savings = 10000
        held.release.signal()
        await first.value

        XCTAssertTrue(asks(wallet, sats: 6000, fromSavings: true), "More than half of Savings")

        node.setNodeForTesting(nil)
        await wallet.updateBalanceState()
        XCTAssertTrue(asks(wallet, sats: 6000, fromSavings: true), "Nothing goes back to an earlier read once the node is gone")
    }

    /// What is stored of the last run can be of another read than what the node reports now.
    func testAPaymentFromSavingsBeforeAnUpdateIsComparedWithWhatTheWalletCanSend() throws {
        let wallet = try openWallet()
        wallet.totalOnchainSats = 50000
        wallet.spendableOnchainBalanceSats = 10000

        XCTAssertFalse(asks(wallet, sats: 5000, fromSavings: true), "Half of Savings")
        XCTAssertTrue(asks(wallet, sats: 5001, fromSavings: true), "More than half of Savings")
    }

    /// Without the node an update counts the last balances read with the outputs, and a landed sweep in them only once.
    func testAnUpdateAfterTheNodeIsGoneCountsBesideASweep() async throws {
        let held = try TransferServiceHoldingAnUpdate(
            storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node
        )
        held.sweep = sweep(sats: 1000)
        transfers = held
        let wallet = try openWallet()
        let read = SetUpNode(isRunning: true, savings: 50000)
        read.outputs = [LDKNode.SpendableUtxo(outpoint: LDKNode.OutPoint(txid: "sweep", vout: 0), valueSats: 1000)]
        node.setNodeForTesting(read)
        defer { node.setNodeForTesting(nil) }
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalOnchainSats, 49000)
        XCTAssertEqual(wallet.balanceInTransferToSavings, 1000)

        node.setNodeForTesting(nil)
        held.sweep = sweep(sats: 3000)
        await wallet.updateBalanceState()

        XCTAssertEqual(wallet.totalOnchainSats, 49000)
        XCTAssertEqual(wallet.balanceInTransferToSavings, 3000)
    }

    /// Savings would be too low by a sweep they don't hold any more.
    func testASweepThatIsGoneIsNotTakenOffSavingsWithoutTheNode() async throws {
        let held = try TransferServiceHoldingAnUpdate(
            storage: Bitkit.TransferStorage(defaults: makeIsolatedDefaults()), lightningService: node
        )
        held.sweep = sweep(sats: 1000)
        transfers = held
        let wallet = try openWallet()
        let read = SetUpNode(isRunning: true, savings: 50000)
        read.outputs = [LDKNode.SpendableUtxo(outpoint: LDKNode.OutPoint(txid: "sweep", vout: 0), valueSats: 1000)]
        node.setNodeForTesting(read)
        defer { node.setNodeForTesting(nil) }
        await wallet.updateBalanceState()
        XCTAssertEqual(wallet.totalOnchainSats, 49000)

        (read.savings, read.outputs) = (49000, [])
        await node.refreshCache()
        node.setNodeForTesting(nil)
        await wallet.updateBalanceState()

        XCTAssertEqual(wallet.totalOnchainSats, 49000)
    }

    private func sweep(sats: UInt64) -> Bitkit.Transfer {
        Bitkit.Transfer(
            id: "sweep", type: .coopClose, amountSats: sats, channelId: "swept channel", createdAt: 1,
            sweepShares: ["sweep": Bitkit.SweepShare(channelSats: sats, totalSats: sats)]
        )
    }
}

/// What the app's preferences hold after each write of one of the keys, as an app that stopped there would find them.
private final class StoredValues: NSObject {
    private(set) var domains: [[String: Any]] = []
    private let keys: [String]

    init(of keys: [String]) {
        self.keys = keys
        super.init()
        for key in keys {
            UserDefaults.standard.addObserver(self, forKeyPath: key, context: nil)
        }
    }

    func stop() {
        for key in keys {
            UserDefaults.standard.removeObserver(self, forKeyPath: key)
        }
    }

    override func observeValue(forKeyPath _: String?, of _: Any?, change _: [NSKeyValueChangeKey: Any]?, context _: UnsafeMutableRawPointer?) {
        domains.append(Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:])
    }
}

/// Once `holds` is set, holds each balance update where it settles transfers, before it reads the node, until the release.
@MainActor
private final class HeldTransferService: Bitkit.TransferService, @unchecked Sendable {
    var holds = false
    private var held: [CheckedContinuation<Void, Never>] = []

    override func syncTransferStates() async throws {
        await hold()
    }

    private func hold() async {
        guard holds else { return }
        await withCheckedContinuation { held.append($0) }
    }

    func waitUntilHeld() async {
        while held.isEmpty {
            await Task.yield()
        }
    }

    func release() {
        holds = false
        held.forEach { $0.resume() }
        held = []
    }
}

/// Holds one balance update right after it read the node's balances, until `release`.
private final class TransferServiceHoldingAnUpdate: Bitkit.TransferService, @unchecked Sendable {
    let isHeld = XCTestExpectation(description: "balances read")
    let release = DispatchSemaphore(value: 0)
    private let holds = OSAllocatedUnfairLock(initialState: false)
    /// The transfer under way besides the stored ones, which nothing settles.
    var sweep: Bitkit.Transfer?

    func holdNext() {
        holds.withLock { $0 = true }
    }

    override func getActiveTransfers() throws -> [Bitkit.Transfer] {
        let isNext = holds.withLock { holds in
            defer { holds = false }
            return holds
        }
        if isNext {
            isHeld.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        return try super.getActiveTransfers() + [sweep].compactMap { $0 }
    }
}

/// The on-chain wallet of a node with its outputs.
private final class HeldOutputs: LDKNode.OnchainPayment, @unchecked Sendable {
    private let outputs: [LDKNode.SpendableUtxo]

    init(_ outputs: [LDKNode.SpendableUtxo]) {
        self.outputs = outputs
        super.init(noPointer: NoPointer())
    }

    @available(*, unavailable)
    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("init(unsafeFromRawPointer:) has not been implemented")
    }

    override func listSpendableOutputs() throws -> [LDKNode.SpendableUtxo] {
        outputs
    }
}

/// Answers what a refresh of the cached values reads.
private final class SetUpNode: Node, @unchecked Sendable {
    private let running: Bool
    var savings: UInt64
    var outputs: [LDKNode.SpendableUtxo] = []
    var claims: [LightningBalance] = []
    var syncedAt: UInt64?
    /// Whether the next refresh waits for `release` with what it read.
    var holds = false
    let isHeld = XCTestExpectation(description: "read")
    let release = DispatchSemaphore(value: 0)

    init(isRunning: Bool, savings: UInt64) {
        (running, self.savings) = (isRunning, savings)
        super.init(noPointer: NoPointer())
    }

    @available(*, unavailable)
    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("init(unsafeFromRawPointer:) has not been implemented")
    }

    /// A wallet model told that Spark became ready can sync its state while the node is set.
    override func nodeId() -> String {
        "02"
    }

    override func status() -> NodeStatus {
        NodeStatus(
            isRunning: running, currentBestBlock: BestBlock(blockHash: String(repeating: "0", count: 64), height: 0),
            latestLightningWalletSyncTimestamp: nil, latestOnchainWalletSyncTimestamp: syncedAt, latestFeeRateCacheUpdateTimestamp: nil,
            latestRgsSnapshotTimestamp: nil, latestPathfindingScoresSyncTimestamp: nil, latestNodeAnnouncementBroadcastTimestamp: nil,
            latestChannelMonitorArchivalHeight: nil
        )
    }

    override func listBalances() -> BalanceDetails {
        BalanceDetails(
            totalOnchainBalanceSats: savings, spendableOnchainBalanceSats: savings, totalAnchorChannelsReserveSats: 0,
            totalLightningBalanceSats: 0, lightningBalances: claims, pendingBalancesFromChannelClosures: []
        )
    }

    override func onchainPayment() -> LDKNode.OnchainPayment {
        HeldOutputs(outputs)
    }

    /// The wallet model's own refresh can read what channels can be funded with while the node is set.
    override func getBalanceForAddressType(addressType _: LDKNode.AddressType) throws -> AddressTypeBalance {
        AddressTypeBalance(totalSats: 0, spendableSats: 0)
    }

    override func listPeers() -> [PeerDetails] {
        []
    }

    override func listChannels() -> [ChannelDetails] {
        if holds {
            holds = false
            isHeld.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        return []
    }
}

/// Answers what a refresh reads, with the balance and the deposits a test sets.
private final class BalanceSdk: BreezSdk, @unchecked Sendable {
    private let lock = NSLock()
    private var _balanceSats: UInt64 = 0
    private var _deposits: [DepositInfo] = []
    private var _payments: [Payment] = []
    private var reads = 0
    private var held: CheckedContinuation<Void, Never>?
    /// The reads, counted from one, that fail and that wait for `release()`.
    var failingReads: Set<Int> = []
    var heldReads: Set<Int> = []
    var holdsClaim = false
    var holdsQuote = false
    var quoteExpiresAt: UInt64 = 0
    private(set) var quotes = 0
    /// Runs while a withdrawal is quoted.
    var onQuote: @MainActor () -> Void = {}
    /// Runs as a withdrawal is sent, which fails with what it throws.
    var onSend: @MainActor () async throws -> Void = {}
    private var _lastSyncedAt: UInt64 = 1
    private var _syncsAsked = 0
    private var _syncAskedAt: UInt64 = 0

    /// The second in which the last sync was asked for.
    var syncAskedAt: UInt64 {
        lock.withLock { _syncAskedAt }
    }

    var lastSyncedAt: UInt64 {
        get { lock.withLock { _lastSyncedAt } }
        set { lock.withLock { _lastSyncedAt = newValue } }
    }

    var syncsAsked: Int {
        lock.withLock { _syncsAsked }
    }

    func waitUntilHeld(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 500 where lock.withLock({ held == nil }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(lock.withLock { held == nil }, "Nothing was held", file: file, line: line)
    }

    func release() {
        lock.withLock {
            // A claim or a quote that only gets here now isn't left waiting.
            (holdsClaim, holdsQuote) = (false, false)
            defer { held = nil }
            return held
        }?.resume()
    }

    var balanceSats: UInt64 {
        get { lock.withLock { _balanceSats } }
        set { lock.withLock { _balanceSats = newValue } }
    }

    var deposits: [DepositInfo] {
        get { lock.withLock { _deposits } }
        set { lock.withLock { _deposits = newValue } }
    }

    var payments: [Payment] {
        get { lock.withLock { _payments } }
        set { lock.withLock { _payments = newValue } }
    }

    init() {
        super.init(noPointer: NoPointer())
    }

    @available(*, unavailable)
    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("init(unsafeFromRawPointer:) has not been implemented")
    }

    override func getInfo(request _: GetInfoRequest) async throws -> GetInfoResponse {
        let read = lock.withLock {
            reads += 1
            return reads
        }
        if heldReads.contains(read) {
            await withCheckedContinuation { continuation in lock.withLock { held = continuation } }
        }
        if failingReads.contains(read) {
            throw URLError(.timedOut)
        }
        return GetInfoResponse(
            identityPubkey: "02", balanceSats: balanceSats, tokenBalances: [:], recoverableFundsSats: 0, lastSyncError: nil,
            lastSyncedAt: lastSyncedAt
        )
    }

    override func listUnclaimedDeposits(request _: ListUnclaimedDepositsRequest) async throws -> ListUnclaimedDepositsResponse {
        ListUnclaimedDepositsResponse(deposits: deposits)
    }

    override func listPayments(request _: ListPaymentsRequest) async throws -> ListPaymentsResponse {
        ListPaymentsResponse(payments: payments)
    }

    override func syncWallet(request _: SyncWalletRequest) async throws -> SyncWalletResponse {
        lock.withLock {
            _syncsAsked += 1
            _syncAskedAt = UInt64(Date().timeIntervalSince1970)
        }
        return SyncWalletResponse(lastSyncError: nil, lastSyncedAt: lastSyncedAt)
    }

    override func claimDeposit(request _: ClaimDepositRequest) async throws -> ClaimDepositResponse {
        if holdsClaim {
            await withCheckedContinuation { continuation in lock.withLock { held = continuation } }
        }
        return ClaimDepositResponse(outcome: .submitted)
    }

    override func prepareSendPayment(request _: PrepareSendPaymentRequest) async throws -> PrepareSendPaymentResponse {
        quotes += 1
        await onQuote()
        if holdsQuote {
            await withCheckedContinuation { continuation in lock.withLock { held = continuation } }
        }
        let fee = SendOnchainSpeedFeeQuote(userFeeSat: 1000, l1BroadcastFeeSat: 470)
        let savings = BitcoinAddressDetails(
            address: "bcrt1q-savings", network: .regtest, source: PaymentRequestSource(bip21Uri: nil, bip353Address: nil)
        )
        return PrepareSendPaymentResponse(
            paymentMethod: .bitcoinAddress(address: savings, feeQuote: SendOnchainFeeQuote(
                id: "quote", expiresAt: quoteExpiresAt, speedFast: fee, speedMedium: fee, speedSlow: fee, isEstimate: false
            )),
            amount: 40000, tokenIdentifier: nil, conversionEstimate: nil, feePolicy: .feesIncluded
        )
    }

    override func sendPayment(request _: SendPaymentRequest) async throws -> SendPaymentResponse {
        try await onSend()
        return SendPaymentResponse(payment: Payment(
            id: "withdrawal", paymentType: .send, status: .pending, amount: 38530, fees: 1470, timestamp: 1, method: .withdraw,
            details: .withdraw(txId: "withdrawal", vout: 0, destinationAddress: "bcrt1q-savings"), conversionDetails: nil
        ))
    }

    /// An exit then asks the chain.
    override func recommendedFees() async throws -> BreezSdkSpark.RecommendedFees {
        throw URLError(.timedOut)
    }

    override func disconnect() async throws {}
}
