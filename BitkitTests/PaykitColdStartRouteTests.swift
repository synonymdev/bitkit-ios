@testable import Bitkit
import BitkitCore
import Paykit
import XCTest

/// Payments to a contact opened while the wallet still starts: the node connects its channels, and their balance is known
/// a moment after they are.
@MainActor
final class PaykitColdStartRouteTests: XCTestCase {
    private let lnurl = PaykitEndpoint(
        methodId: "btc-lightning-lnurl",
        value: "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserxfq5fns"
    )
    private let onchain = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x")

    override func setUp() async throws {
        snapshotAppDefaultsDomain()
        ToastWindowManager.shared.hideToast()
    }

    override func tearDown() async throws {
        ToastWindowManager.shared.hideToast()
    }

    // MARK: - Asking the router

    func testABalanceThatFollowsItsChannelIsReadBeforeAPaymentIsRefused() async {
        let app = sendingApp()
        var wallet = wallet()

        let outcome = await route(app, wallet: { wallet }, refreshBalances: { wallet = self.wallet(lightningSats: 50000) })

        XCTAssertEqual(outcome, .direct)
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    func testAPaymentOpenedWhileTheChannelConnectsIsPaidOnceItIsUsable() async {
        let app = sendingApp()

        let early = await route(app, wallet: { self.wallet(hasUsableChannels: false) })

        XCTAssertEqual(early, .waiting)
        XCTAssertNil(ToastWindowManager.shared.currentToast, "Nothing is known yet that could be said")

        let later = await route(app, wallet: { self.wallet(lightningSats: 50000) })

        XCTAssertEqual(later, .direct)
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    func testASavingsPaymentWaitsForTheFirstSync() async {
        let app = sendingApp(source: .onchain)

        let early = await route(app, source: .savings, wallet: { self.wallet(hasSyncedSavings: false) })
        XCTAssertEqual(early, .waiting)

        let later = await route(app, source: .savings, wallet: { self.wallet(onchainSats: 50000) })
        XCTAssertEqual(later, .direct)
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    func testAStartedWalletWithoutAWayToPaySaysSoOnce() async {
        let app = sendingApp()

        let first = await route(app, wallet: { self.wallet() })

        XCTAssertEqual(first, .refused)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteBalanceToast")

        ToastWindowManager.shared.hideToast()
        let again = await route(app, wallet: { self.wallet(lightningSats: 1) }, wasRefused: true)

        XCTAssertEqual(again, .refused)
        XCTAssertNil(ToastWindowManager.shared.currentToast, "A balance that changes doesn't repeat the message")
    }

    func testAChannelThatNeverConnectsIsNotWaitedForForever() async {
        let app = sendingApp()

        let outcome = await route(app, wallet: { self.wallet(hasUsableChannels: false) }, isWaitOver: true)

        XCTAssertEqual(outcome, .refused)
        XCTAssertNotNil(ToastWindowManager.shared.currentToast)
    }

    func testARouterThatNeverAnswersIsNotWaitedForForever() async {
        let app = sendingApp()
        let wallet = wallet()
        let router = HeldRouter()

        let outcome = await SparkManager.firstOf(timeout: 3) {
            await self.route(app, wallet: { wallet }, timeout: 0.05, router: router.route)
        }

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteNoneToast")
        XCTAssertEqual(router.asks, 1, "The time is for the whole answer, however often the router is asked")

        router.answer(.success(.service(leg: sparkLeg)))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(app.paykitRoute?.serviceLeg, "A late answer changes nothing")
    }

    func testAChannelThatIsStillOfflineDoesNotStartTheWaitForTheRouterAnew() async {
        for wasRefused in [false, true] {
            ToastWindowManager.shared.hideToast()
            let app = sendingApp()
            let wallet = wallet(hasUsableChannels: false)
            let router = HeldRouter()

            let outcome = await SparkManager.firstOf(timeout: 3) {
                await self.route(app, wallet: { wallet }, wasRefused: wasRefused, timeout: 0.05, router: router.route)
            }

            XCTAssertEqual(outcome, .refused, "Refused before: \(wasRefused)")
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, wasRefused ? nil : "PaykitRouteNoneToast")
            XCTAssertEqual(router.asks, 1)
            router.answer(.failure(CancellationError()))
        }
    }

    func testARouterThatFailsIsAskedOnceMoreAndThenThePaymentIsRefused() async {
        let app = sendingApp()
        var asks = 0

        let outcome = await route(app, wallet: { self.wallet() }, router: { _, _, _, _, _ in
            asks += 1
            throw URLError(.notConnectedToInternet)
        })

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(asks, 2)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteNoneToast")
    }

    func testAPaymentClosedWhileTheBalanceIsReadIsLeftAlone() async {
        let app = sendingApp()

        let outcome = await route(app, wallet: { self.wallet() }, refreshBalances: { app.contactPaymentContext = nil })

        XCTAssertEqual(outcome, .stale)
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    func testWhatEachSourceWaitsFor() {
        for source in [PaykitRouteService.Source.spending, .savings] {
            XCTAssertFalse(wallet().isStarting(for: source))
            XCTAssertTrue(wallet(isNodeRunning: false).isStarting(for: source))
        }
        XCTAssertTrue(wallet(hasUsableChannels: false).isStarting(for: .spending))
        XCTAssertFalse(wallet(hasChannels: false, hasUsableChannels: false).isStarting(for: .spending), "No channel can connect")
        XCTAssertTrue(wallet(isSparkStarting: true).isStarting(for: .spending))
        XCTAssertFalse(wallet(hasUsableChannels: false, isSparkStarting: true).isStarting(for: .savings))
        XCTAssertTrue(wallet(hasSyncedSavings: false).isStarting(for: .savings))
        XCTAssertFalse(wallet(hasSyncedSavings: false).isStarting(for: .spending))
    }

    func testAPaymentThatWaitsForTheWalletKeepsTheSwipeLoading() {
        XCTAssertTrue(SendConfirmationView.isSwipeLoading(isFeeRateMissing: false, feeRateLoadFailed: false, isAwaitingRoute: true))
        XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
            walletType: .lightning, isHardwarePayment: false, isHardwareConfirmationUnavailable: false, feeRate: 5, isAwaitingRoute: true
        ))
        XCTAssertNil(SendConfirmationView.refusedRouteSource(after: .waiting, on: .lightning, previous: nil))
        XCTAssertFalse(SendConfirmationView.settlesContactRoute(hasRequest: true, outcome: .waiting))
    }

    // MARK: - Picking the balance to pay from

    func testAContactThatTakesUsdtTooIsPaidFromSpendingOnceItsChannelConnects() async throws {
        let paysFrom = try await sourceAfterScan(isNodeRunning: true, hasChannels: true, channelOutboundSats: 50000)
        XCTAssertEqual(paysFrom, .lightning)
    }

    func testAContactIsPaidFromSpendingWhenTheNodeStillStartsWithKnownChannels() async throws {
        let paysFrom = try await sourceAfterScan(isNodeRunning: false, hasChannels: false, hasKnownChannels: true)
        XCTAssertEqual(paysFrom, .lightning)
    }

    func testAChannelThatCannotPayLeavesThePaymentToSavings() async throws {
        let tooSmall = try await sourceAfterScan(isNodeRunning: true, hasChannels: true, channelOutboundSats: 2000)
        XCTAssertEqual(tooSmall, .onchain)

        let none = try await sourceAfterScan(isNodeRunning: false, hasChannels: false, hasKnownChannels: false)
        XCTAssertEqual(none, .onchain)

        let usable = try await sourceAfterScan(
            isNodeRunning: true, hasChannels: true, hasUsableChannels: true, channelOutboundSats: 50000
        )
        XCTAssertEqual(usable, .onchain, "A usable channel was asked and can't pay")
    }

    // MARK: - Helpers

    private func sendingApp(source: WalletType = .lightning) -> AppViewModel {
        let app = AppViewModel()
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.selectedWalletToPayFrom = source
        app.lnurlPayData = LnurlPayData(
            uri: lnurl.value, callback: "https://example.com/pay", minSendable: 1000, maxSendable: 100_000_000, metadataStr: "[]",
            commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        return app
    }

    private func route(
        _ app: AppViewModel,
        source: PaykitRouteService.Source = .spending,
        wallet: () -> PaykitRouteWallet,
        refreshBalances: () async -> Void = {},
        isWaitOver: Bool = false,
        wasRefused: Bool = false,
        timeout: TimeInterval = PaykitRouteService.screenTimeout,
        router: @escaping PaykitRouteService.Router = PaykitRouteService.router
    ) async -> PaykitRouteOutcome {
        await app.routeContactPaymentOnScreen(
            PaykitRouteUi(endpoints: [lnurl, onchain], offersSparkLeg: false),
            amountSats: 13000,
            source: source,
            request: nil,
            wallet: wallet,
            refreshBalances: refreshBalances,
            isWaitOver: isWaitOver,
            wasRefused: wasRefused,
            timeout: timeout,
            router: router
        )
    }

    private var sparkLeg: ServiceRouteLeg {
        ServiceRouteLeg(
            service: SparkManager.routeService, endpoint: onchain, delivered: .sats(13000), debit: .sats(13300), atomicity: "trusted",
            validUntilUnix: UInt64(Date().timeIntervalSince1970) + 600
        )
    }

    /// A started wallet with a usable channel, unless told otherwise.
    private func wallet(
        isNodeRunning: Bool = true,
        hasChannels: Bool = true,
        hasUsableChannels: Bool = true,
        hasSyncedSavings: Bool = true,
        isSparkStarting: Bool = false,
        lightningSats: Int = 0,
        onchainSats: Int = 0
    ) -> PaykitRouteWallet {
        PaykitRouteWallet(
            isNodeRunning: isNodeRunning,
            hasChannels: hasChannels,
            hasUsableChannels: hasUsableChannels,
            hasSyncedSavings: hasSyncedSavings,
            isSparkStarting: isSparkStarting,
            maxSendLightningSats: lightningSats,
            spendableOnchainSats: onchainSats
        )
    }

    /// Where a contact that takes Lightning, on-chain and USDT is paid from, with an invoice for 13,000 sats no usable channel
    /// can pay.
    private func sourceAfterScan(
        isNodeRunning: Bool,
        hasChannels: Bool,
        hasUsableChannels: Bool = false,
        hasKnownChannels: Bool = true,
        channelOutboundSats: UInt64 = 0
    ) async throws -> WalletType {
        let address = onchain.value
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: isNodeRunning,
                        spendableOnchainBalanceSats: 100_000,
                        totalLightningBalanceSats: channelOutboundSats,
                        hasChannels: hasChannels,
                        hasUsableChannels: hasUsableChannels,
                        hasKnownChannels: hasKnownChannels,
                        channelOutboundSats: channelOutboundSats
                    )
                },
                canSendLightning: { _ in false },
                decodeInvoice: { value in
                    value == address
                        ? .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
                        : .lightning(invoice: LightningInvoice(
                            bolt11: value, paymentHash: Data([1]), amountSatoshis: 13000, timestampSeconds: 1, expirySeconds: 3600,
                            isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
                        ))
                },
                canRouteThroughSpark: { false }
            )
        )
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [
                Self.destination(PaykitBitcoin.lightningBolt11, "invoice"),
                Self.destination("btc-regtest-p2wpkh", address),
                Self.destination(PaykitUsdt.identifier, "0x1111111111111111111111111111111111111111"),
            ]
        )
        XCTAssertTrue(app.claimContactPaymentContext(context))
        try await app.handleScannedData("invoice", claimedContactPaymentContext: context)
        return app.selectedWalletToPayFrom
    }

    private static func destination(_ endpoint: String, _ payload: String) -> PaykitDestination {
        PaykitDestination(
            appId: Data([4]), endpoint: endpoint, payload: payload, payloadHash: Data([5]), amount: PaykitBitcoin.amount(sats: 0)
        )
    }
}

/// A router that answers when the test says so.
@MainActor
final class HeldRouter {
    private(set) var asks = 0
    private var waiting: [CheckedContinuation<PaykitRoute, Error>] = []

    var route: PaykitRouteService.Router {
        { [self] _, _, _, _, _ in try await hold() }
    }

    func answer(_ result: Result<PaykitRoute, Error>) {
        for continuation in waiting {
            continuation.resume(with: result)
        }
        waiting = []
    }

    private func hold() async throws -> PaykitRoute {
        asks += 1
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }
}
