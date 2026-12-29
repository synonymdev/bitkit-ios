@testable import Bitkit
import struct BitkitCore.LightningInvoice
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
    private var transfers: HeldTransferService?

    override func setUp() async throws {
        try await super.setUp()
        snapshotAppDefaultsDomain()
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
            node.setCachedBalancesForTesting(nil)
        }
        (isExiting, transfers) = (false, nil)
        // Another test can have left a deposit on its way.
        try? await spark.wipe(walletIndex: 97)
        spark.sdk = sdk
        node.setCachedBalancesForTesting(nil)
        node.railAttemptsStore = try makeIsolatedDefaults()
    }

    /// What a run of the node left, with 50,000 sats in Savings and what Spark held then in the totals.
    private func leave(channels: Int, spark sats: Int, isKnown: Bool = true) {
        defaults.set(channels + sats, forKey: "totalLightningSats")
        defaults.set(50000 + channels + sats, forKey: "totalBalanceSats")
        defaults.set(isKnown ? [channels, 50000 + channels] : nil, forKey: WalletViewModel.satsWithoutSparkKey)
    }

    private func nodeReports(savings: UInt64, channels: UInt64 = 0) {
        node.setCachedBalancesForTesting(BalanceDetails(
            totalOnchainBalanceSats: savings, spendableOnchainBalanceSats: savings, totalAnchorChannelsReserveSats: 0,
            totalLightningBalanceSats: channels, lightningBalances: [], pendingBalancesFromChannelClosures: []
        ))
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
    }

    func testAReturnWhileASyncedBalanceIsReadLeavesItOld() async {
        spark.appReturnedFromBackground()
        sdk.lastSyncedAt = now() + 60
        sdk.heldReads = [1]
        let synced = Task { await spark.onSdkEvent(.synced) }
        await sdk.waitUntilHeld()

        try? await Task.sleep(for: .milliseconds(1100))
        spark.appReturnedFromBackground()
        sdk.release()
        await synced.value

        XCTAssertTrue(spark.isBalanceFromBeforeAway)
    }

    func testTheSyncThatClaimedADepositDoesNotCountAndOneBegunLaterDoes() async {
        sdk.balanceSats = 100
        await spark.onSdkEvent(.synced)
        XCTAssertFalse(spark.isBalanceFromBeforeAway)

        // At the start of a second, so the claiming sync and the claim fall in the same one.
        await nextSecond()
        sdk.lastSyncedAt = now()
        await spark.onSdkEvent(.claimedDeposits(claimedDeposits: []))
        await spark.onSdkEvent(.synced)
        XCTAssertTrue(spark.isBalanceFromBeforeAway)
        for _ in 0 ..< 500 where sdk.syncsAsked == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sdk.syncsAsked, 1)
        XCTAssertGreaterThan(sdk.syncAskedAt, sdk.lastSyncedAt, "A sync begun in the claim's second would not count")

        sdk.balanceSats = 9100
        sdk.lastSyncedAt = sdk.syncAskedAt
        await spark.onSdkEvent(.synced)
        XCTAssertFalse(spark.isBalanceFromBeforeAway)
        XCTAssertEqual(spark.balanceSats, 9100)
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

    // MARK: Question for more than half

    private func asks(_ wallet: WalletViewModel, sats: UInt64) -> Bool {
        let app = AppViewModel()
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "lnbcrt1", paymentHash: Data(), amountSatoshis: sats, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.selectedWalletToPayFrom = .lightning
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

/// Answers what a refresh reads, with the balance and the deposits a test sets.
private final class BalanceSdk: BreezSdk, @unchecked Sendable {
    private let lock = NSLock()
    private var _balanceSats: UInt64 = 0
    private var _deposits: [DepositInfo] = []
    private var reads = 0
    private var held: CheckedContinuation<Void, Never>?
    /// The reads, counted from one, that fail and that wait for `release()`.
    var failingReads: Set<Int> = []
    var heldReads: Set<Int> = []
    var holdsClaim = false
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
            // A claim that only gets here now isn't left waiting.
            holdsClaim = false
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
        ListPaymentsResponse(payments: [])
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

    override func disconnect() async throws {}
}
