@testable import Bitkit
import BitkitCore
import BreezSdkSpark
import Paykit
import struct Paykit.Amount
import SwiftUI
import XCTest

final class PaykitRouteTests: XCTestCase {
    private let onchain = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x")
    private let lightning = PaykitEndpoint(
        methodId: "btc-lightning-lnurl",
        value: "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserxfq5fns"
    )

    private func sparkLeg(amountSats: UInt64, feeSats: UInt64) -> ServiceRouteLeg {
        ServiceRouteLeg(
            service: SparkManager.routeService,
            endpoint: onchain,
            delivered: .sats(amountSats),
            debit: .sats(amountSats + feeSats),
            atomicity: "trusted",
            validUntilUnix: UInt64(Date().timeIntervalSince1970) + 600
        )
    }

    // MARK: - Request

    func testSpendingOffersEveryEndpointAndSavingsOnlyTheOnchainOnes() {
        let route = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: true)
        let leg = sparkLeg(amountSats: 20000, feeSats: 300)

        let spending = PaykitRouteService.request(
            route: route, amountSats: 20000, source: .spending, lightningSpendableSats: 50000, onchainSpendableSats: 90000,
            serviceLegs: [leg]
        )
        let savings = PaykitRouteService.request(
            route: route, amountSats: 20000, source: .savings, lightningSpendableSats: 50000, onchainSpendableSats: 90000,
            serviceLegs: [leg]
        )

        XCTAssertEqual(spending.contactEndpoints, [lightning, onchain])
        XCTAssertEqual(spending.balances, PaykitBalance.sats(lightning: 50000, onchain: 0, network: Env.bitkitCoreNetwork))
        XCTAssertEqual(spending.serviceLegs, [leg])
        XCTAssertEqual(savings.contactEndpoints, [onchain])
        XCTAssertEqual(savings.balances, PaykitBalance.sats(lightning: 0, onchain: 90000, network: Env.bitkitCoreNetwork))
        XCTAssertTrue(savings.serviceLegs.isEmpty)
    }

    // MARK: - Router outcomes

    func testRouterPaysTheLnurlEndpointItPicksFromSpending() throws {
        let route = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: false)

        let picked = try paykitRoutePayment(
            request: PaykitRouteService.request(
                route: route, amountSats: 20, source: .spending, lightningSpendableSats: 5000, onchainSpendableSats: 0,
                serviceLegs: []
            ),
            network: .regtest
        )

        XCTAssertEqual(picked, .direct(endpoint: lightning))
    }

    func testRouterPaysTheOnchainEndpointItPicksFromSavings() throws {
        let route = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: false)

        let picked = try paykitRoutePayment(
            request: PaykitRouteService.request(
                route: route, amountSats: 20000, source: .savings, lightningSpendableSats: 0, onchainSpendableSats: 90000,
                serviceLegs: []
            ),
            network: .regtest
        )

        XCTAssertEqual(picked, .direct(endpoint: onchain))
    }

    func testRouterTakesTheSparkLegToAnOnchainOnlyContactFromSpending() throws {
        let route = PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true)
        let leg = sparkLeg(amountSats: 20000, feeSats: 300)

        let picked = try paykitRoutePayment(
            request: PaykitRouteService.request(
                route: route, amountSats: 20000, source: .spending, lightningSpendableSats: 50000, onchainSpendableSats: 0,
                serviceLegs: [leg]
            ),
            network: .regtest
        )

        XCTAssertEqual(picked, .service(leg: leg))
        var routed = route
        routed.serviceLeg = leg
        XCTAssertEqual(routed.totalFeeSat, 300)
        XCTAssertEqual(routed.deliveredSat, 20000)
    }

    func testRouterFindsNoneWithoutABalanceThatReachesTheContact() throws {
        let route = PaykitRouteUi(endpoints: [onchain], offersSparkLeg: false)

        let picked = try paykitRoutePayment(
            request: PaykitRouteService.request(
                route: route, amountSats: 20000, source: .savings, lightningSpendableSats: 0, onchainSpendableSats: 5000,
                serviceLegs: []
            ),
            network: .regtest
        )

        guard case .none = picked else { return XCTFail("Expected no route, got \(picked)") }
        XCTAssertTrue(PaykitRouteService.isBalanceShort(amountSats: 20000, lightningSpendableSats: 0, onchainSpendableSats: 5000))
        XCTAssertFalse(PaykitRouteService.isBalanceShort(amountSats: 20000, lightningSpendableSats: 0, onchainSpendableSats: 90000))
    }

    // MARK: - Spark leg offer

    func testSparkLegIsOfferedForAnOnchainContactWhileSparkCanRoute() {
        let onchainOnly = ContactPaymentContext(
            publicKey: "contact",
            destinations: [Self.destination("btc-regtest-p2wpkh", onchain.value)]
        )

        XCTAssertEqual(
            PaykitRouteService.routeUi(for: onchainOnly, canRouteThroughSpark: true)?.offersSparkLeg,
            true
        )
        XCTAssertEqual(
            PaykitRouteService.routeUi(for: onchainOnly, canRouteThroughSpark: false)?.offersSparkLeg,
            false
        )
        let usdtOnly = ContactPaymentContext(publicKey: "contact", destinations: [
            Self.destination(PaykitUsdt.identifier, "0x0000000000000000000000000000000000000001"),
        ])
        XCTAssertNil(PaykitRouteService.routeUi(for: usdtOnly, canRouteThroughSpark: true))
    }

    func testASparkWithdrawalIsWeighedAgainstSparksBalanceNotTheLightningLimit() {
        let route = PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true)
        var quoted = route
        quoted.serviceLeg = sparkLeg(amountSats: 999_000, feeSats: 500)

        // Lightning's limit of 997,506 sats never caps a withdrawal from Spark's 1,000,000.
        XCTAssertEqual(
            PaykitRouteService.sparkWithdrawalValidity(route: route, amountSats: 999_000, sparkBalanceSats: 1_000_000),
            true,
            "continue asks spark for a quote"
        )
        XCTAssertEqual(
            PaykitRouteService.sparkWithdrawalValidity(route: quoted, amountSats: 999_000, sparkBalanceSats: 1_000_000),
            true,
            "the quoted debit fits spark's balance"
        )
        XCTAssertEqual(
            PaykitRouteService.sparkWithdrawalValidity(route: quoted, amountSats: 999_000, sparkBalanceSats: 999_499),
            false,
            "a debit past spark's balance can't be sent"
        )
        XCTAssertNil(
            PaykitRouteService.sparkWithdrawalValidity(route: route, amountSats: 1_000_001, sparkBalanceSats: 1_000_000),
            "past spark's balance, lightning's limit decides"
        )
        XCTAssertNil(
            PaykitRouteService.sparkWithdrawalValidity(
                route: PaykitRouteUi(endpoints: [onchain], offersSparkLeg: false),
                amountSats: 999_000,
                sparkBalanceSats: 1_000_000
            ),
            "without a spark leg, lightning's limit decides"
        )
    }

    func testAnUnfundedRequestReachesConfirmWhileSparkCanCarryIt() throws {
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [Self.destination("btc-regtest-p2wpkh", onchain.value)]
        )
        let offered = try XCTUnwrap(PaykitRouteService.routeUi(for: context, canRouteThroughSpark: true))
        let direct = try XCTUnwrap(PaykitRouteService.routeUi(for: context, canRouteThroughSpark: false))

        XCTAssertFalse(
            SendSheet.rejectsUnfundedOnchainRequest(route: offered, hasSyncedSavings: true),
            "Confirm routes it from Spending through Spark"
        )
        XCTAssertTrue(SendSheet.rejectsUnfundedOnchainRequest(route: direct, hasSyncedSavings: true))
        XCTAssertTrue(SendSheet.rejectsUnfundedOnchainRequest(route: nil, hasSyncedSavings: true))
        XCTAssertFalse(
            SendSheet.rejectsUnfundedOnchainRequest(route: nil, hasSyncedSavings: false),
            "Savings may hold more once this start's sync is in"
        )
    }

    @MainActor
    func testAHardwareWalletPickOnAmountDropsTheSparkLeg() {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        var routed = PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true)
        routed.serviceLeg = sparkLeg(amountSats: 20000, feeSats: 2190)
        app.paykitRoute = routed
        app.selectedWalletToPayFrom = .lightning

        SendAmountView.selectWallet(of: .hardware(walletId: "trezor"), app: app, wallet: WalletViewModel())

        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        XCTAssertNil(app.paykitRoute?.serviceLeg, "Confirm must never describe the Spark leg for a hardware wallet's send")
        XCTAssertEqual(app.paykitRoute?.endpoints, routed.endpoints)

        app.paykitRoute = routed
        SendAmountView.selectWallet(of: .savings, app: app, wallet: WalletViewModel())
        XCTAssertEqual(app.paykitRoute, routed, "Savings asks the router again on Continue")
    }

    /// Its invoice asks for another amount, or for none and gets the 3,000 sats entered, which Spending pays, also after the
    /// way back.
    @MainActor
    func testACodePaidOnChainStartsFromTheAmountItsAddressAsksFor() {
        snapshotAppDefaultsDomain()
        for invoiceSats in [3000, 0] as [UInt64] {
            for source in [SendFundingSource.savings, .hardware(walletId: "trezor")] {
                let name = "\(source), invoice: \(invoiceSats)"
                let (app, wallet) = codeOnSpending(invoiceSats: invoiceSats, onchainSats: 2000)

                SendAmountView.selectWallet(of: source, app: app, wallet: wallet)

                XCTAssertEqual(app.selectedWalletToPayFrom, .onchain, name)
                XCTAssertEqual(wallet.sendAmountSats, 2000, name)

                SendAmountView.selectWallet(of: .hardware(walletId: "other"), app: app, wallet: wallet)
                XCTAssertEqual(wallet.sendAmountSats, 2000, name)
                SendAmountView.selectWallet(of: .spending, app: app, wallet: wallet)

                XCTAssertEqual(app.selectedWalletToPayFrom, .lightning, name)
                XCTAssertEqual(wallet.sendAmountSats, 3000, name)

                SendAmountView.selectWallet(of: source, app: app, wallet: wallet)
                wallet.sendAmountSats = 2500
                SendAmountView.selectWallet(of: .spending, app: app, wallet: wallet)
                XCTAssertEqual(wallet.sendAmountSats, invoiceSats == 0 ? 2500 : 3000, "\(name), another amount entered on Savings")
            }
        }
    }

    /// Amount goes to Spending by itself when the hardware wallet picked before is gone.
    @MainActor
    func testAmountShowsWhatWasEnteredOnceACodeIsBackOnSpending() async {
        snapshotAppDefaultsDomain()
        let (app, wallet) = codeOnSpending(invoiceSats: 0, onchainSats: 20000)
        app.payOnchain(from: wallet)
        let hwSend = HwSendCoordinator(retainedSends: .inMemory())
        hwSend.selectWallet("gone")

        let screen = showAmount(app, wallet: wallet, hwSend: hwSend)
        await waitUntil("back on Spending") { app.selectedWalletToPayFrom == .lightning }

        XCTAssertEqual(screen.amount.amountSats, 3000)
        XCTAssertEqual(wallet.sendAmountSats, 3000)
    }

    /// The speeds list Instant beside Savings' own, and Confirm opens them, where Savings holds the 2,000 sats of the address
    /// and Spending the 3,000 of the invoice.
    @MainActor
    func testACodeCanSwitchWhereEachBalanceCoversItsOwnAmount() {
        snapshotAppDefaultsDomain()
        for (savings, spending, expected) in [(2500, 3500, true), (1500, 3500, false), (3500, 2500, false)] {
            let (app, wallet) = codeOnSpending(invoiceSats: 3000, onchainSats: 2000)
            wallet.spendableOnchainBalanceSats = savings
            wallet.maxSendLightningSats = spending

            XCTAssertEqual(app.canSwitchWallet(wallet), expected, "Spending, \(savings) and \(spending)")
            app.payOnchain(from: wallet)
            XCTAssertEqual(app.canSwitchWallet(wallet), expected, "Savings, \(savings) and \(spending)")
        }
    }

    /// A code on Spending, reviewed for 3,000 sats.
    @MainActor
    private func codeOnSpending(invoiceSats: UInt64, onchainSats: UInt64) -> (app: AppViewModel, wallet: WalletViewModel) {
        let (app, wallet) = (AppViewModel(), WalletViewModel())
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "code-invoice", paymentHash: Data(), amountSatoshis: invoiceSats,
            timestampSeconds: UInt64(Date().timeIntervalSince1970), expirySeconds: 3600, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.scannedOnchainInvoice = OnChainInvoice(address: "bcrt1qcode", amountSatoshis: onchainSats, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 3000
        return (app, wallet)
    }

    func testAnLnurlOutsideItsLimitsLeavesTheSparkLegToTheRouter() throws {
        let route = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: true, lnurl: lnurlData(minSendableMsats: 5_000_000))
        let leg = sparkLeg(amountSats: 1000, feeSats: 2190)

        let below = PaykitRouteService.request(
            route: route,
            amountSats: 1000,
            source: .spending,
            lightningSpendableSats: 4000,
            onchainSpendableSats: 0,
            serviceLegs: [leg]
        )
        XCTAssertEqual(below.contactEndpoints, [onchain], "An LNURL that refuses the amount must never win over the Spark leg")

        let within = PaykitRouteService.request(
            route: route,
            amountSats: 6000,
            source: .spending,
            lightningSpendableSats: 10000,
            onchainSpendableSats: 0,
            serviceLegs: []
        )
        XCTAssertEqual(within.contactEndpoints, [lightning, onchain])

        // A request for 500.5 sats, which are 501 to the router.
        let price = Amount(asset: PaykitBitcoin.asset, value: "0.000005005")
        let context = ContactPaymentContext(publicKey: "contact", incomingPaymentRequest: Self.request(price), destinations: [
            Self.destination(lightning.methodId, lightning.value, amount: price), Self.destination(onchain.methodId, onchain.value, amount: price),
        ])
        var ofRequest = try XCTUnwrap(PaykitRouteService.routeUi(for: context, canRouteThroughSpark: true))
        for (least, endpoints) in [(500_500, [lightning, onchain]), (500_501, [onchain])] as [(UInt64, [PaykitEndpoint])] {
            ofRequest.lnurl = lnurlData(minSendableMsats: least)
            let asked = PaykitRouteService.request(
                route: ofRequest,
                amountSats: 501,
                source: .spending,
                lightningSpendableSats: 4000,
                onchainSpendableSats: 0,
                serviceLegs: [leg]
            )
            XCTAssertEqual(asked.contactEndpoints, endpoints, "\(least)")
        }
    }

    /// A route built after the scan, once Spark became ready, holds a contact's LNURL that was never decoded; the router
    /// can still pick it, so the pick decodes it.
    @MainActor
    func testAnLnurlTheRouterPicksWithoutDecodedDataIsDecoded() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let route = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: true)
        let decoded = lnurlData(minSendableMsats: 1000)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.selectedWalletToPayFrom = .lightning
        let lightning = lightning
        var decodedValues: [String] = []

        let outcome = await app.routeContactPayment(
            route,
            amountSats: 2000,
            source: .spending,
            lightningSpendableSats: 10000,
            onchainSpendableSats: 0,
            request: nil,
            router: { _, _, _, _, _ in .direct(endpoint: lightning) },
            decodeEndpoint: { value in
                decodedValues.append(value)
                return .lnurlPay(data: decoded)
            }
        )

        XCTAssertEqual(outcome, .direct)
        XCTAssertEqual(decodedValues, [lightning.value])
        XCTAssertEqual(app.lnurlPayData, decoded)
        XCTAssertEqual(app.paykitRoute?.lnurl, decoded, "a later pick reuses the decoded LNURL")
    }

    /// Its service is asked only then, and can stay silent.
    @MainActor
    func testAnLnurlTheRouterPicksIsntWaitedForLongerThanItsLimit() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.selectedWalletToPayFrom = .lightning
        let lightning = lightning
        let data = lnurlData(minSendableMsats: 1000)
        let start = ContinuousClock.now

        let outcome = await app.routeContactPayment(
            PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: true),
            amountSats: 2000,
            source: .spending,
            lightningSpendableSats: 10000,
            onchainSpendableSats: 0,
            request: nil,
            router: { _, _, _, _, _ in .direct(endpoint: lightning) },
            detailsLimit: .milliseconds(50),
            decodeEndpoint: { _ in
                try await Task { try await Task.sleep(for: .seconds(10)) }.value
                return .lnurlPay(data: data)
            }
        )

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.title, t("wallet__send_paykit_no_route__title"))
        XCTAssertNil(app.lnurlPayData, "Nothing is there to pay")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        ToastWindowManager.shared.hideToast()
    }

    @MainActor
    func testTheRouterIsAskedWithTheLnurlItsLimitsComeFrom() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let route = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: true)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.lnurlPayData = lnurlData(minSendableMsats: 5_000_000)
        app.selectedWalletToPayFrom = .lightning
        var asked: PaykitRouteUi?

        _ = await app.routeContactPayment(
            route,
            amountSats: 1000,
            source: .spending,
            lightningSpendableSats: 4000,
            onchainSpendableSats: 0,
            request: nil
        ) { route, _, _, _, _ in
            asked = route
            return .service(leg: self.sparkLeg(amountSats: 1000, feeSats: 2190))
        }

        XCTAssertEqual(asked?.lnurl, app.lnurlPayData, "The router must see the LNURL's limits")
    }

    @MainActor
    func testAContactWhoseLnurlMinimumLightningPaysStillOffersSparkPastTheLightningLimit() async throws {
        snapshotAppDefaultsDomain()
        let lnurl = LnurlPayData(
            uri: lightning.value,
            callback: "https://example.com/pay",
            minSendable: 1_000_000,
            maxSendable: 2_000_000_000,
            metadataStr: "[]",
            commentAllowed: nil,
            allowsNostr: false,
            nostrPubkey: nil
        )
        let address = onchain.value
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: true,
                        spendableOnchainBalanceSats: 0,
                        totalLightningBalanceSats: 997_506,
                        hasChannels: false,
                        hasUsableChannels: false
                    )
                },
                canSendLightning: { $0 <= 997_506 },
                decodeInvoice: { value in
                    value == address
                        ? .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
                        : .lnurlPay(data: lnurl)
                },
                canRouteThroughSpark: { true }
            )
        )
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [
                Self.destination(PaykitBitcoin.lightningLnurl, lightning.value),
                Self.destination("btc-regtest-p2wpkh", address),
                Self.destination(PaykitUsdt.identifier, "0x1111111111111111111111111111111111111111"),
            ]
        )
        XCTAssertTrue(app.claimContactPaymentContext(context))

        try await app.handleScannedData(lightning.value, claimedContactPaymentContext: context)

        XCTAssertEqual(app.lnurlPayData, lnurl)
        XCTAssertEqual(
            app.paykitRoute?.offersSparkLeg,
            true,
            "Lightning pays the LNURL's minimum, but a 999,000-sat payment past its 997,506 limit still needs Spark"
        )
    }

    /// A hardware wallet's own Send stays on-chain where another one pays the contact from Spending.
    @MainActor
    func testAContactIsOfferedASwapFromSpendingOnlyOutsideAHardwareWalletsOwnSend() async throws {
        let key = "PUBKY_SWAPS_ROUTES"
        let original = ProcessInfo.processInfo.environment[key]
        defer {
            if let original {
                setenv(key, original, 1)
            } else {
                unsetenv(key)
            }
        }
        setenv(key, "true", 1)
        let address = onchain.value
        let sends: [(scope: ScanHandlingScope, offersSwap: Bool)] = [(.unrestricted, true), (.onchainPayments, false)]
        for (scope, offersSwap) in sends {
            let app = AppViewModel(
                sheetViewModel: SheetViewModel(),
                navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(
                    state: {
                        ScanPaymentState(
                            isNodeRunning: false,
                            spendableOnchainBalanceSats: 0,
                            totalLightningBalanceSats: 10000,
                            hasChannels: true,
                            hasUsableChannels: true
                        )
                    },
                    canSendLightning: { $0 <= 10000 },
                    decodeInvoice: { _ in
                        .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
                    },
                    canRouteThroughSpark: { false }
                )
            )
            let context = ContactPaymentContext(publicKey: "contact", destinations: [Self.destination("btc-regtest-p2wpkh", address)])
            XCTAssertTrue(app.claimContactPaymentContext(context))

            try await app.handleScannedData(address, claimedContactPaymentContext: context, scope: scope)

            XCTAssertEqual(app.scannedOnchainInvoice?.address, address, "\(scope)")
            XCTAssertEqual(app.paykitSwapRoute != nil, offersSwap, "\(scope)")
            XCTAssertEqual(app.selectedWalletToPayFrom, offersSwap ? .lightning : .onchain, "\(scope)")
        }
    }

    func testALightningPayableContactRoutesDirectWithoutASparkQuote() async throws {
        let route = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: true)
        var quotes = 0

        let direct = try await PaykitRouteService.route(
            route, amountSats: 2000, source: .spending, lightningSpendableSats: 50000, onchainSpendableSats: 0
        ) { _, _ in quotes += 1; return [] }
        XCTAssertEqual(direct, .direct(endpoint: lightning))
        XCTAssertEqual(quotes, 0, "Spark's quote is never fetched for a payment Lightning makes")

        let leg = sparkLeg(amountSats: 60000, feeSats: 300)
        let routed = try await PaykitRouteService.route(
            route, amountSats: 60000, source: .spending, lightningSpendableSats: 50000, onchainSpendableSats: 0
        ) { endpoints, amountSats in
            quotes += 1
            XCTAssertEqual(endpoints, [self.onchain])
            XCTAssertEqual(amountSats, 60000)
            return [leg]
        }
        XCTAssertEqual(routed, .service(leg: leg), "An amount past Lightning's limit still takes the quoted Spark leg")
        XCTAssertEqual(quotes, 1)
    }

    @MainActor
    func testANoneRouteNamesTheLnurlLimitTheAmountMissed() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        defer { ToastWindowManager.shared.hideToast() }
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.lnurlPayData = lnurlData(minSendableMsats: 1_000_000)
        app.selectedWalletToPayFrom = .lightning

        let outcome = await app.routeContactPayment(
            PaykitRouteUi(endpoints: [lightning], offersSparkLeg: false),
            amountSats: 500,
            source: .spending,
            lightningSpendableSats: 50000,
            onchainSpendableSats: 0,
            request: nil
        )

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(
            ToastWindowManager.shared.currentToast?.accessibilityIdentifier,
            "LnurlPayAmountTooLowToast",
            "A contact with a working LNURL is payable, only not at this amount"
        )
    }

    /// An exit spends what every quoted leg counts on, also one quoted before it started.
    @MainActor
    func testAnExitThatStartsDuringALaterQuoteLeavesNoSparkLeg() async throws {
        let fee = SendOnchainSpeedFeeQuote(userFeeSat: 750, l1BroadcastFeeSat: 1440)
        var quotes = 0
        var startsExit = false
        func legs() async throws -> Int {
            quotes = 0
            return try await PaykitRouteService.sparkLegs(to: [onchain, onchain], amountSats: 9000, quote: { endpoint, amountSats in
                quotes += 1
                return try SparkManager.withdrawalRouteLeg(
                    endpoint: endpoint, amountSats: amountSats, fee: fee, validUntilUnix: 0, balanceSats: 50000
                )
            }, isExiting: { startsExit && quotes == 2 }).count
        }

        let usual = try await legs()
        XCTAssertEqual(usual, 2)

        startsExit = true
        let exiting = try await legs()
        XCTAssertEqual(exiting, 0)
    }

    @MainActor
    func testASparkBalanceTooSmallForTheAmountLeavesItToTheSwapFallback() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        defer { ToastWindowManager.shared.hideToast() }
        ToastWindowManager.shared.hideToast()
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.selectedWalletToPayFrom = .lightning
        let fee = SendOnchainSpeedFeeQuote(userFeeSat: 750, l1BroadcastFeeSat: 1440)

        let outcome = await app.routeContactPayment(
            PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true),
            amountSats: 20000,
            source: .spending,
            lightningSpendableSats: 500_000,
            onchainSpendableSats: 0,
            request: nil,
            hasSwapFallback: true
        ) { route, amountSats, source, lightningSats, onchainSats in
            try await PaykitRouteService.route(
                route, amountSats: amountSats, source: source, lightningSpendableSats: lightningSats, onchainSpendableSats: onchainSats
            ) { endpoints, amountSats in
                try await PaykitRouteService.sparkLegs(to: endpoints, amountSats: amountSats) { endpoint, amountSats in
                    try SparkManager.withdrawalRouteLeg(
                        endpoint: endpoint, amountSats: amountSats, fee: fee, validUntilUnix: 0, balanceSats: 1000
                    )
                }
            }
        }

        XCTAssertEqual(outcome, .swapFallback, "Spark's 1,000 sats can't carry 20,000, so a swap provider pays it from Lightning")
        XCTAssertNil(ToastWindowManager.shared.currentToast, "The swap quote follows, so no refusal shows")
        XCTAssertNil(app.paykitRoute?.serviceLeg)
    }

    @MainActor
    func testASparkLegItsFeeTakesPastTheBalanceShowsTheBalanceCopy() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        defer { ToastWindowManager.shared.hideToast() }
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.selectedWalletToPayFrom = .lightning
        let fee = SendOnchainSpeedFeeQuote(userFeeSat: 750, l1BroadcastFeeSat: 1440)

        let outcome = await app.routeContactPayment(
            PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true),
            amountSats: 9000,
            source: .spending,
            lightningSpendableSats: 10000,
            onchainSpendableSats: 0,
            request: nil
        ) { route, amountSats, source, lightningSats, onchainSats in
            try await PaykitRouteService.route(
                route, amountSats: amountSats, source: source, lightningSpendableSats: lightningSats, onchainSpendableSats: onchainSats
            ) { endpoints, amountSats in
                try await PaykitRouteService.sparkLegs(to: endpoints, amountSats: amountSats) { endpoint, amountSats in
                    try SparkManager.withdrawalRouteLeg(
                        endpoint: endpoint, amountSats: amountSats, fee: fee, validUntilUnix: 0, balanceSats: 10000
                    )
                }
            }
        }

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(
            ToastWindowManager.shared.currentToast?.accessibilityIdentifier,
            "PaykitRouteBalanceToast",
            "Spark holds 10,000 but the 9,000 withdrawal takes 11,190 with its fee, so the balance is what falls short"
        )
    }

    @MainActor
    func testAMixedBitcoinContactWithoutUsdtOpensOnAmountWithTheSparkLeg() async throws {
        snapshotAppDefaultsDomain()
        let lnurl = lnurlData(minSendableMsats: 5_000_000)
        let address = onchain.value
        let sheets = SheetViewModel()
        let app = AppViewModel(
            sheetViewModel: sheets,
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: true,
                        spendableOnchainBalanceSats: 0,
                        totalLightningBalanceSats: 10000,
                        hasChannels: false,
                        hasUsableChannels: false
                    )
                },
                canSendLightning: { $0 <= 10000 },
                decodeInvoice: { value in
                    value == address
                        ? .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
                        : .lnurlPay(data: lnurl)
                },
                canRouteThroughSpark: { true }
            )
        )
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [Self.destination(PaykitBitcoin.lightningLnurl, lightning.value), Self.destination("btc-regtest-p2wpkh", address)]
        )
        XCTAssertFalse(context.requiresAssetSelection)
        XCTAssertTrue(app.claimContactPaymentContext(context))

        try await app.handleScannedData(lightning.value, claimedContactPaymentContext: context)
        PaymentNavigationHelper.openPaymentSheet(
            app: app,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared,
            sheetViewModel: sheets
        )

        XCTAssertEqual(app.paykitRoute?.offersSparkLeg, true, "2,000 sats below the LNURL's 5,000 minimum can still go through Spark")
        XCTAssertEqual(app.scannedOnchainInvoice?.address, address)
        XCTAssertEqual(sheets.sendSheetItem?.initialRoute, .amount, "Amount picks the source, so the amount reaches the router")
    }

    /// Nothing the wallet holds is known before the node runs, so the payment is only kept until it can be read again.
    @MainActor
    func testAContactsLnurlReadWhileTheNodeIsOffWaitsForIt() async throws {
        snapshotAppDefaultsDomain()
        ToastWindowManager.shared.hideToast()
        let lnurl = lnurlData(minSendableMsats: 5_000_000)
        var isNodeRunning = false
        let app = scanApp(isNodeRunning: { isNodeRunning }, lnurl: lnurl, canRouteThroughSpark: false)
        let context = ContactPaymentContext(
            publicKey: "contact", destinations: [Self.destination(PaykitBitcoin.lightningLnurl, lightning.value)]
        )
        XCTAssertTrue(app.claimContactPaymentContext(context))

        try await app.handleScannedData(lightning.value, claimedContactPaymentContext: context)
        XCTAssertEqual(app.lnurlPayData, lnurl, "The payment opens and waits for the node")
        XCTAssertTrue(app.contactPaymentAwaitsNode)
        XCTAssertNil(ToastWindowManager.shared.currentToast)

        isNodeRunning = true
        try await app.handleScannedData(lightning.value, claimedContactPaymentContext: context)
        XCTAssertEqual(app.lnurlPayData, lnurl)
        XCTAssertFalse(app.contactPaymentAwaitsNode, "Read again with the node, it goes on to its review")
    }

    /// A wallet without channels needs no node for an invoice Spark alone pays.
    @MainActor
    func testAContactsInvoiceReadWhileTheNodeIsOffWaitsUnlessSparkAlonePaysIt() async throws {
        snapshotAppDefaultsDomain()
        for (isRequest, sparkAlonePays) in [(true, false), (true, true), (false, true)] {
            let app = AppViewModel(
                sheetViewModel: SheetViewModel(),
                navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(
                    state: {
                        ScanPaymentState(
                            isNodeRunning: false, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 10000,
                            hasChannels: false, hasUsableChannels: false, hasChannelFreeRail: true
                        )
                    },
                    canSendLightning: { $0 <= 10000 },
                    decodeInvoice: { value in
                        .lightning(invoice: LightningInvoice(
                            bolt11: value, paymentHash: Data([1]), amountSatoshis: 1000, timestampSeconds: 1, expirySeconds: 3600,
                            isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
                        ))
                    },
                    sparkAlonePays: { _, _ in sparkAlonePays }
                )
            )
            let context = ContactPaymentContext(
                publicKey: "contact", incomingPaymentRequest: isRequest ? Self.request(PaykitBitcoin.amount(sats: 1000)) : nil,
                destinations: [Self.destination(PaykitBitcoin.lightningBolt11, "lnbcrt1fake", sats: isRequest ? 1000 : 0)]
            )
            XCTAssertTrue(app.claimContactPaymentContext(context))

            try await app.handleScannedData("lnbcrt1fake", claimedContactPaymentContext: context)

            XCTAssertEqual(app.scannedLightningInvoice?.bolt11, "lnbcrt1fake")
            XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
            XCTAssertEqual(app.contactPaymentAwaitsNode, !(isRequest && sparkAlonePays))
        }
    }

    @MainActor
    func testAScannedLnurlIsStillRefusedWhileTheNodeIsOff() async throws {
        snapshotAppDefaultsDomain()
        let app = scanApp(isNodeRunning: { false }, lnurl: lnurlData(minSendableMsats: 5_000_000), canRouteThroughSpark: false)

        try await app.handleScannedData(lightning.value)

        XCTAssertNil(app.lnurlPayData)
        XCTAssertFalse(app.contactPaymentAwaitsNode)
    }

    @MainActor
    func testAMixedBitcoinContactReadWhileTheNodeIsOffPicksItsSourceOnceTheNodeRuns() async throws {
        snapshotAppDefaultsDomain()
        var isNodeRunning = false
        let app = scanApp(isNodeRunning: { isNodeRunning }, lnurl: lnurlData(minSendableMsats: 5_000_000), canRouteThroughSpark: true)
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [
                Self.destination(PaykitBitcoin.lightningLnurl, lightning.value), Self.destination("btc-regtest-p2wpkh", onchain.value),
            ]
        )
        XCTAssertTrue(app.claimContactPaymentContext(context))

        try await app.handleScannedData(lightning.value, claimedContactPaymentContext: context)
        XCTAssertTrue(app.contactPaymentAwaitsNode)

        isNodeRunning = true
        try await app.handleScannedData(lightning.value, claimedContactPaymentContext: context)
        XCTAssertFalse(app.contactPaymentAwaitsNode)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning, "The channels that came up can pay it")
    }

    @MainActor
    func testUsdtIsNotPickedOnlyBecauseTheNodeIsOff() async throws {
        snapshotAppDefaultsDomain()
        SettingsViewModel.shared.usdtPreference = .enabled
        try XCTSkipUnless(SettingsViewModel.shared.isUsdtEnabled)
        let app = scanApp(
            isNodeRunning: { false }, lnurl: lnurlData(minSendableMsats: 5_000_000), canRouteThroughSpark: false, usdtBalance: 5_000_000
        )
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [
                Self.destination(PaykitBitcoin.lightningLnurl, lightning.value), Self.destination("btc-regtest-p2wpkh", onchain.value),
                Self.destination(PaykitUsdt.identifier, "0x1111111111111111111111111111111111111111"),
            ]
        )
        XCTAssertTrue(app.claimContactPaymentContext(context))

        try await app.handleScannedData(lightning.value, claimedContactPaymentContext: context)

        XCTAssertFalse(app.paykitUsesUsdt, "The Bitcoin balances read as zero without the node")
        XCTAssertTrue(app.contactPaymentAwaitsNode)
    }

    /// A wallet whose channels hold 10,000 sats, which only a running node can tell.
    @MainActor
    private func scanApp(
        isNodeRunning: @escaping () -> Bool, lnurl: LnurlPayData, canRouteThroughSpark: Bool, usdtBalance: UInt64? = nil
    ) -> AppViewModel {
        let address = onchain.value
        return AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: isNodeRunning(),
                        spendableOnchainBalanceSats: 0,
                        totalLightningBalanceSats: isNodeRunning() ? 10000 : 0,
                        hasChannels: isNodeRunning(),
                        hasUsableChannels: isNodeRunning()
                    )
                },
                canSendLightning: { isNodeRunning() && $0 <= 10000 },
                decodeInvoice: { value in
                    value == address
                        ? .onChain(invoice: OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil))
                        : .lnurlPay(data: lnurl)
                },
                canRouteThroughSpark: { canRouteThroughSpark }
            ),
            usdtBalance: { usdtBalance }
        )
    }

    /// The payment names the wallet's first choice of a kind, so that is what the review has to show.
    @MainActor
    func testTheFirstDestinationOfEachKindIsShownAndPaid() async throws {
        snapshotAppDefaultsDomain()
        let taproot = "bcrt1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqc8gma6"
        let segwit = onchain.value
        var decoded: [String] = []
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: true, spendableOnchainBalanceSats: 0, totalLightningBalanceSats: 10000,
                        hasChannels: false, hasUsableChannels: false
                    )
                },
                canSendLightning: { $0 <= 10000 },
                decodeInvoice: { value in
                    decoded.append(value)
                    return switch value {
                    case let uri where uri.hasPrefix("lnurl"):
                        .lnurlPay(data: LnurlPayData(
                            uri: uri, callback: "https://example.com/pay", minSendable: 1000, maxSendable: 100_000_000, metadataStr: "[]",
                            commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
                        ))
                    case let bolt11 where bolt11.hasPrefix("invoice"):
                        .lightning(invoice: LightningInvoice(
                            bolt11: bolt11, paymentHash: Data([1]), amountSatoshis: 0, timestampSeconds: 1, expirySeconds: 3600,
                            isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
                        ))
                    default: .onChain(invoice: OnChainInvoice(address: value, amountSatoshis: 0, label: nil, message: nil, params: nil))
                    }
                },
                canRouteThroughSpark: { true }
            )
        )
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [
                Self.destination(PaykitBitcoin.lightningLnurl, "lnurl-a"), Self.destination(PaykitBitcoin.lightningLnurl, "lnurl-b"),
                Self.destination(PaykitBitcoin.lightningBolt11, "invoice-a"), Self.destination(PaykitBitcoin.lightningBolt11, "invoice-b"),
                Self.destination("btc-regtest-p2tr", taproot), Self.destination("btc-regtest-p2wpkh", segwit),
            ]
        )
        XCTAssertTrue(app.claimContactPaymentContext(context))

        try await app.handleScannedData("lnurl-a", claimedContactPaymentContext: context)

        XCTAssertEqual(app.lnurlPayData?.uri, "lnurl-a")
        XCTAssertEqual(app.scannedLightningInvoice?.bolt11, "invoice-a")
        XCTAssertEqual(app.scannedOnchainInvoice?.address, taproot)
        for kind in [PaykitDestinationKind.lnurl, .bolt11, .onchain] {
            XCTAssertEqual(app.paykitDestination(for: kind)?.payload, context.destination(kind)?.payload, "\(kind)")
        }
        XCTAssertEqual(decoded, ["lnurl-a", "invoice-a", taproot], "One that isn't shown can't keep the payment from opening")
    }

    private func lnurlData(minSendableMsats: UInt64) -> LnurlPayData {
        LnurlPayData(
            uri: lightning.value,
            callback: "https://example.com/pay",
            minSendable: minSendableMsats,
            maxSendable: 100_000_000,
            metadataStr: "[]",
            commentAllowed: nil,
            allowsNostr: false,
            nostrPubkey: nil
        )
    }

    /// Contact A's LNURL decode (a network fetch) is slow; the user dismisses A and opens contact B before it returns.
    @MainActor
    func testAnLnurlDecodeThatReturnsAfterThePaymentChangedNeverLandsOnTheNextOne() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let contactA = ContactPaymentContext(publicKey: "contacta")
        let contactB = ContactPaymentContext(publicKey: "contactb")
        let routeA = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: true)
        let routeB = PaykitRouteUi(endpoints: [lightning], offersSparkLeg: false)
        var lnurlA = lnurlData(minSendableMsats: 1000)
        lnurlA.callback = "https://contact-a.example/pay"
        var lnurlB = lnurlData(minSendableMsats: 1000)
        lnurlB.callback = "https://contact-b.example/pay"
        app.contactPaymentContext = contactA
        app.selectedWalletToPayFrom = .lightning
        let lightning = lightning

        let outcome = await app.routeContactPayment(
            routeA,
            amountSats: 2000,
            source: .spending,
            lightningSpendableSats: 10000,
            onchainSpendableSats: 0,
            request: nil,
            router: { _, _, _, _, _ in .direct(endpoint: lightning) },
            decodeEndpoint: { _ in
                // While A's LNURL is fetched, A's sheet is dismissed and contact B's send opens with B's LNURL.
                app.resetSendState()
                app.contactPaymentContext = contactB
                app.paykitRoute = routeB
                app.selectedWalletToPayFrom = .lightning
                app.lnurlPayData = lnurlB
                return .lnurlPay(data: lnurlA)
            }
        )

        XCTAssertEqual(outcome, .stale)
        XCTAssertEqual(app.lnurlPayData?.callback, lnurlB.callback, "contact B's send must never pay contact A's LNURL")
        XCTAssertNil(app.paykitRoute?.lnurl, "contact A's LNURL must not land on contact B's route")
    }

    @MainActor
    func testADirectPaymentToTheAddressOnScreenKeepsWhatItsInvoiceSays() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.selectedWalletToPayFrom = .onchain
        app.scannedOnchainInvoice = OnChainInvoice(address: onchain.value, amountSatoshis: 20000, label: "Shop", message: nil, params: nil)
        let picked = PaykitEndpoint(methodId: onchain.methodId, value: onchain.value.uppercased())

        let outcome = await app.routeContactPayment(
            PaykitRouteUi(endpoints: [picked], offersSparkLeg: false),
            amountSats: 20000,
            source: .savings,
            lightningSpendableSats: 0,
            onchainSpendableSats: 50000,
            request: nil
        ) { _, _, _, _, _ in .direct(endpoint: picked) }

        XCTAssertEqual(outcome, .direct)
        XCTAssertEqual(app.scannedOnchainInvoice?.label, "Shop")
    }

    // MARK: - Reviewing Spending again

    /// The app's review of 20,000 sats to an on-chain contact from Spending, by the swap of `provider` or by Spark.
    @MainActor
    private func spendingReview(swapOf provider: String?) -> (app: AppViewModel, context: ContactPaymentContext) {
        snapshotAppDefaultsDomain()
        setenv("PUBKY_SWAPS_ROUTES", "true", 1)
        addTeardownBlock { unsetenv("PUBKY_SWAPS_ROUTES") }
        ToastWindowManager.shared.hideToast()
        let app = AppViewModel()
        let context = ContactPaymentContext(publicKey: "contact", destinations: [PaykitDestination(
            appId: Data([4]), endpoint: onchain.methodId, payload: onchain.value, payloadHash: Data([5]), amount: PaykitBitcoin.amount(sats: 20000)
        )])
        app.contactPaymentContext = context
        app.scannedOnchainInvoice = OnChainInvoice(address: onchain.value, amountSatoshis: 0, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .lightning
        app.paykitRoute = PaykitRouteUi(
            endpoints: [onchain], offersSparkLeg: true, serviceLeg: provider == nil ? sparkLeg(amountSats: 20000, feeSats: 300) : nil
        )
        app.paykitSwapRoute = provider.map { PaykitSwapRoute(endpoint: onchain, quote: swapQuote($0, debitSats: 20100), providerName: $0) }
        return (app, context)
    }

    private func swapQuote(_ provider: String, debitSats: UInt64) -> PubkySwapRouteQuote {
        PubkySwapRouteQuote(
            providerPubky: provider, quoteId: "quote", endpoint: onchain, deliveredSat: 20000, lockSat: 20000, debitSat: debitSats,
            serviceFeeSat: 0, providerOnchainFeeSat: 0, claimFeeSat: 0, totalFeeSat: 0, atomicity: "", validUntilUnix: 0, providersQuoted: 1
        )
    }

    @MainActor
    private func reroute(
        _ review: (app: AppViewModel, context: ContactPaymentContext), route: BitkitCore.PaykitRoute, swap: PubkySwapRouteQuote?,
        whileRouting: @escaping () -> Void = {}
    ) async -> Bool {
        await review.app.rerouteSpending(
            review.context, amountSats: 20000, lightningSpendableSats: 50000, savingsSats: 0, contacts: [],
            router: { _, _, _, _, _ in
                whileRouting()
                return route
            },
            quoteSwap: { _, _, _ in swap }
        )
    }

    @MainActor
    func testASparkReviewSpendingCannotPayAnyMoreComesBackWithTheSwap() async {
        let review = spendingReview(swapOf: nil)

        let isRouted = await reroute(review, route: .none(reason: ""), swap: swapQuote("provider", debitSats: 20100))

        XCTAssertTrue(isRouted)
        XCTAssertEqual(review.app.paykitSwapRoute?.quote?.providerPubky, "provider")
        XCTAssertEqual(review.app.paykitSwapRoute?.reviewedFeeSats, 351)
        XCTAssertNil(review.app.paykitRoute?.serviceLeg)
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    @MainActor
    func testASwapReviewComesBackWithSparkOrTheNextProvider() async {
        let review = spendingReview(swapOf: "first")

        var isRouted = await reroute(review, route: .none(reason: ""), swap: swapQuote("second", debitSats: 20200))
        XCTAssertTrue(isRouted)
        XCTAssertEqual(review.app.paykitSwapRoute?.quote?.providerPubky, "second")
        XCTAssertEqual(review.app.paykitSwapRoute?.reviewedFeeSats, 452)

        let leg = sparkLeg(amountSats: 20000, feeSats: 300)
        isRouted = await reroute(review, route: .service(leg: leg), swap: nil)
        XCTAssertTrue(isRouted)
        XCTAssertNil(review.app.paykitSwapRoute)
        XCTAssertEqual(review.app.paykitRoute?.serviceLeg, leg)
    }

    @MainActor
    func testAReviewSpendingHasNoOtherWayForStaysAsItWas() async {
        for provider in [nil, "first"] {
            let review = spendingReview(swapOf: provider)
            let (route, swap) = (review.app.paykitRoute, review.app.paykitSwapRoute)

            let isRouted = await reroute(review, route: .none(reason: ""), swap: nil)

            XCTAssertFalse(isRouted)
            XCTAssertEqual(review.app.paykitRoute, route)
            XCTAssertEqual(review.app.paykitSwapRoute, swap)
        }
    }

    @MainActor
    func testAReviewWhoseNewWayNeverComesStaysAsItWas() async {
        let review = spendingReview(swapOf: nil)
        let route = review.app.paykitRoute
        let router = HeldRouter()

        let isRouted = await SparkManager.firstOf(timeout: 3) {
            await review.app.rerouteSpending(
                review.context, amountSats: 20000, lightningSpendableSats: 50000, savingsSats: 0, contacts: [],
                timeout: 0.05, router: router.route, quoteSwap: { _, _, _ in nil }
            )
        }

        XCTAssertEqual(isRouted, false)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteNoneToast")
        router.answer(.success(.service(leg: sparkLeg(amountSats: 20000, feeSats: 900))))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(review.app.paykitRoute, route, "A late answer changes nothing")
        XCTAssertEqual(review.app.selectedWalletToPayFrom, .lightning)
    }

    @MainActor
    func testAnAmountWhoseRouterNeverAnswersIsRefused() async {
        let (app, route) = spendingAmount()
        let router = HeldRouter()

        let outcome = await SparkManager.firstOf(timeout: 3) {
            await self.continueAmount(app, route, within: 0.05, router: router.route)
        }

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteNoneToast")
        router.answer(.success(.service(leg: sparkLeg(amountSats: 20000, feeSats: 300))))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(app.paykitRoute?.serviceLeg, "A late answer changes nothing")
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    @MainActor
    func testAnAmountLeftWhileItsRouterNeverAnswersLeavesTheNextOneAlone() async {
        let (app, route) = spendingAmount()
        let router = HeldRouter()
        let leg = sparkLeg(amountSats: 20000, feeSats: 300)
        let left = Task { await self.continueAmount(app, route, within: 0.3, router: router.route) }
        while router.asks == 0 {
            await Task.yield()
        }

        app.resetSendState()
        openSpendingAmount(app, route)
        let outcome = await continueAmount(app, route, within: 3) { _, _, _, _, _ in .service(leg: leg) }
        XCTAssertEqual(outcome, .leg)

        let leftOutcome = await left.value
        XCTAssertEqual(leftOutcome, .stale)
        XCTAssertNil(ToastWindowManager.shared.currentToast, "The amount that was left says nothing on the next one")
        router.answer(.success(.service(leg: sparkLeg(amountSats: 20000, feeSats: 900))))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(app.paykitRoute?.serviceLeg, leg, "A late answer changes nothing")
    }

    @MainActor
    func testAnAmountEditedDuringItsQuoteSaysNothingOnceTheRoutersTimeIsUp() async {
        let (app, route) = spendingAmount()
        let screen = showAmount(app)
        let router = HeldRouter()
        let first = Task {
            await screen.continuing.run {
                _ = try? await screen.continuing.quote { await self.continueAmount(app, route, within: 3, router: router.route) }
            }
        }
        await waitUntil("the router is asked") { router.asks == 1 }

        screen.edit(2000)
        await first.value

        XCTAssertNil(ToastWindowManager.shared.currentToast, "Nobody continued with 2,000 sats")
        XCTAssertEqual(app.paykitRoute, route)
        router.answer(.success(.none(reason: "")))
    }

    @MainActor
    func testContinueWorksAgainRightAfterTheAmountIsEdited() async {
        let (app, route) = spendingAmount()
        let screen = showAmount(app)
        let router = HeldRouter()
        let first = Task {
            await screen.continuing.run {
                _ = try? await screen.continuing.quote { await self.continueAmount(app, route, within: 60, router: router.route) }
            }
        }
        await waitUntil("the router is asked") { router.asks == 1 }

        screen.edit(2000)
        await waitUntil("Continue is free") { !screen.continuing.isRunning }
        let leg = sparkLeg(amountSats: 2000, feeSats: 30)
        var outcome: PaykitRouteOutcome?
        await screen.continuing.run {
            outcome = try? await screen.continuing.quote {
                await self.continueAmount(app, route, amountSats: 2000, within: 60) { _, _, _, _, _ in .service(leg: leg) }
            }
        }
        XCTAssertEqual(outcome, .leg)

        router.answer(.success(.service(leg: sparkLeg(amountSats: 20000, feeSats: 300))))
        await first.value
        XCTAssertEqual(app.paykitRoute?.serviceLeg, leg, "The answer for the amount before changes nothing")
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    @MainActor
    func testTheSameAmountReportedAgainKeepsItsQuote() async throws {
        let (app, route) = spendingAmount()
        let screen = showAmount(app)
        let router = HeldRouter()
        var outcome: PaykitRouteOutcome?
        let first = Task {
            await screen.continuing.run {
                outcome = try? await screen.continuing.quote { await self.continueAmount(app, route, within: 60, router: router.route) }
            }
        }
        await waitUntil("the router is asked") { router.asks == 1 }

        screen.edit(20000)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(screen.continuing.isRunning)

        router.answer(.success(.service(leg: sparkLeg(amountSats: 20000, feeSats: 300))))
        await first.value
        XCTAssertEqual(outcome, .leg)
    }

    @MainActor
    func testAQuoteAnsweredAfterASignOutTellsNothing() async {
        for leaves in [false, true] {
            for fails in [false, true] {
                let context = ContactPaymentContext(publicKey: "contact", destinations: [])
                let continuing = SendAmountContinue()
                var answer: Result<Int, Error>?

                await continuing.run {
                    do {
                        answer = try await .success(continuing.quote(for: context) {
                            if leaves {
                                ToastWindowManager.shared.removePaymentToasts()
                            }
                            if fails {
                                throw URLError(.timedOut)
                            }
                            return 1
                        })
                    } catch {
                        answer = .failure(error)
                    }
                }

                let name = "signed out: \(leaves), fails: \(fails)"
                switch answer {
                case .success: XCTAssertFalse(leaves || fails, name)
                case let .failure(error): XCTAssertEqual(error is CancellationError, leaves, name)
                case nil: XCTFail(name)
                }
            }
        }
    }

    @MainActor
    private struct AmountScreen {
        let continuing = SendAmountContinue()
        let amount = AmountInputViewModel()
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())

        func edit(_ sats: UInt64) {
            amount.updateFromSats(sats, currency: currency)
        }
    }

    /// Shows Amount with 20,000 sats. A test can't tap its Continue, so it runs `continuing` itself.
    @MainActor
    private func showAmount(_ app: AppViewModel, wallet: WalletViewModel? = nil, hwSend: HwSendCoordinator? = nil) -> AmountScreen {
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let screen = AmountScreen()
        screen.amount.isSeeded = true
        screen.edit(20000)
        let view = SendAmountView(
            navigationPath: .constant([]), hwSend: hwSend ?? HwSendCoordinator(retainedSends: .inMemory()),
            amountViewModel: screen.amount, continuing: screen.continuing
        )
        .environment(HwWalletManager())
        .environment(UsdtWalletManager())
        .environmentObject(app)
        .environmentObject(ContactsManager())
        .environmentObject(screen.currency)
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(wallet ?? WalletViewModel())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
        }
        return screen
    }

    @MainActor
    private func waitUntil(_ name: String, line: UInt = #line, _ isDone: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !isDone(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(isDone(), name, line: line)
    }

    /// An amount being paid to an on-chain contact from Spending, which only the router can price.
    @MainActor
    private func spendingAmount() -> (app: AppViewModel, route: PaykitRouteUi) {
        snapshotAppDefaultsDomain()
        ToastWindowManager.shared.hideToast()
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        let app = AppViewModel()
        let route = PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true)
        openSpendingAmount(app, route)
        return (app, route)
    }

    @MainActor
    private func openSpendingAmount(_ app: AppViewModel, _ route: PaykitRouteUi) {
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.paykitRoute = route
        app.selectedWalletToPayFrom = .lightning
    }

    /// Continue on `amountSats`, whose router has `seconds` for its answer.
    @MainActor
    private func continueAmount(
        _ app: AppViewModel, _ route: PaykitRouteUi, amountSats: UInt64 = 20000, within seconds: TimeInterval,
        router: @escaping PaykitRouteService.Router
    ) async -> PaykitRouteOutcome {
        await app.routeContactPayment(
            route, amountSats: amountSats, source: .spending, lightningSpendableSats: 50000, onchainSpendableSats: 0, request: nil,
            deadline: Date().addingTimeInterval(seconds), router: router
        )
    }

    @MainActor
    func testANewWayNeverLandsOnThePaymentOpenedMeanwhile() async {
        let review = spendingReview(swapOf: nil)
        let next = PaykitRouteUi(endpoints: [lightning], offersSparkLeg: false)

        let isRouted = await reroute(review, route: .none(reason: ""), swap: swapQuote("provider", debitSats: 20100)) {
            review.app.contactPaymentContext = ContactPaymentContext(publicKey: "next")
            review.app.paykitRoute = next
        }

        XCTAssertFalse(isRouted)
        XCTAssertEqual(review.app.paykitRoute, next)
        XCTAssertNil(review.app.paykitSwapRoute)
    }

    @MainActor
    func testARouteThatReturnsAfterItsPaymentChangedNeverLandsOnTheNextOne() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let contactA = ContactPaymentContext(publicKey: "contacta")
        let contactB = ContactPaymentContext(publicKey: "contactb")
        let routeA = PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true)
        let routeB = PaykitRouteUi(endpoints: [lightning], offersSparkLeg: false)
        app.contactPaymentContext = contactA
        app.paykitRoute = routeA

        let outcome = await app.routeContactPayment(
            routeA,
            amountSats: 20000,
            source: .spending,
            lightningSpendableSats: 50000,
            onchainSpendableSats: 0,
            request: nil
        ) { _, _, _, _, _ in
            // Contact A's sheet is dismissed and contact B's opens while Spark quotes A's leg.
            app.contactPaymentContext = contactB
            app.paykitRoute = routeB
            return .service(leg: self.sparkLeg(amountSats: 20000, feeSats: 300))
        }

        XCTAssertEqual(outcome, .stale)
        XCTAssertEqual(app.paykitRoute, routeB, "contact A's leg must never pay contact B")
    }

    @MainActor
    func testARouteThatReturnsAfterTheSourceChangedNeverRestoresIt() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let route = PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.paykitRoute = route
        app.selectedWalletToPayFrom = .lightning

        let outcome = await app.routeContactPayment(
            route,
            amountSats: 20000,
            source: .spending,
            lightningSpendableSats: 50000,
            onchainSpendableSats: 0,
            request: nil
        ) { _, _, _, _, _ in
            // The user goes back to Savings while Spark quotes the Spending leg.
            app.selectedWalletToPayFrom = .onchain
            return .service(leg: self.sparkLeg(amountSats: 20000, feeSats: 300))
        }

        XCTAssertEqual(outcome, .stale)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain, "a superseded Spending quote must not take the source back")
        XCTAssertNil(app.paykitRoute?.serviceLeg)
    }

    @MainActor
    func testARouteSupersededByANewerOneIsDropped() async {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let route = PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.paykitRoute = route
        app.selectedWalletToPayFrom = .lightning
        var newer: PaykitRouteOutcome?

        let older = await app.routeContactPayment(
            route,
            amountSats: 20000,
            source: .spending,
            lightningSpendableSats: 50000,
            onchainSpendableSats: 0,
            request: nil
        ) { _, _, _, _, _ in
            // A new amount asks the router again before the first quote returns.
            newer = await app.routeContactPayment(
                route,
                amountSats: 30000,
                source: .spending,
                lightningSpendableSats: 50000,
                onchainSpendableSats: 0,
                request: nil
            ) { _, _, _, _, _ in .service(leg: self.sparkLeg(amountSats: 30000, feeSats: 300)) }
            return .service(leg: self.sparkLeg(amountSats: 20000, feeSats: 300))
        }

        XCTAssertEqual(newer, .leg)
        XCTAssertEqual(older, .stale)
        XCTAssertEqual(app.paykitRoute?.serviceLeg?.deliveredSat, 30000, "the older amount's leg must not replace the newer one")
    }

    @MainActor
    func testADirectRerouteFromBolt11BackToLnurlPaysTheLnurl() async {
        let (app, route, bolt11, lnurl) = openLightningContact()

        let first = await routeDirectly(app, route, to: bolt11)
        XCTAssertEqual(first, .direct)
        XCTAssertNil(app.lnurlPayData)

        let second = await routeDirectly(app, app.paykitRoute ?? route, to: lnurl)
        XCTAssertEqual(second, .direct)
        XCTAssertEqual(app.lnurlPayData?.uri, lnurl.value, "the LNURL pick must pay the LNURL, not the skipped invoice")
        XCTAssertNil(app.scannedLightningInvoice)
    }

    @MainActor
    func testADirectRerouteFromLnurlBackToBolt11PaysTheInvoice() async {
        let (app, route, bolt11, lnurl) = openLightningContact()

        let first = await routeDirectly(app, route, to: lnurl)
        XCTAssertEqual(first, .direct)
        XCTAssertNil(app.scannedLightningInvoice, "the LNURL pick must not leave the invoice to pay")

        let second = await routeDirectly(app, app.paykitRoute ?? route, to: bolt11)
        XCTAssertEqual(second, .direct)
        XCTAssertEqual(app.scannedLightningInvoice?.bolt11, bolt11.value)
        XCTAssertNil(app.lnurlPayData)
    }

    @MainActor
    func testARerouteFromBolt11ToLnurlBelowItsMinimumShowsTheMinimumToast() async {
        let (app, route, bolt11, lnurl) = openLightningContact(lnurlMinSendableMsats: 1_000_000)
        defer { ToastWindowManager.shared.hideToast() }

        let first = await routeDirectly(app, route, to: bolt11)
        XCTAssertEqual(first, .direct)
        XCTAssertNil(app.lnurlPayData)

        let second = await routeDirectly(app, app.paykitRoute ?? route, to: lnurl, amountSats: 500)
        XCTAssertEqual(second, .direct)
        XCTAssertEqual(app.lnurlPayData?.uri, lnurl.value)
        XCTAssertFalse(app.validateRoutedLnurlAmount(amountSats: 500), "the restored LNURL's minimum must stop Confirm")
        let toast = ToastWindowManager.shared.currentToast
        XCTAssertEqual(toast?.accessibilityIdentifier, "LnurlPayAmountTooLowToast")
        XCTAssertEqual(toast?.title, t("wallet__lnurl_pay__error_min__title"))
        XCTAssertEqual(toast?.description, t(
            "wallet__lnurl_pay__error_min__description",
            variables: ["amount": CurrencyFormatter.formatSats(1000)]
        ))
    }

    @MainActor
    func testARerouteFromBolt11ToLnurlAboveItsMaximumShowsTheMaximumToast() async {
        let (app, route, bolt11, lnurl) = openLightningContact(lnurlMaxSendableMsats: 3_000_000)
        defer { ToastWindowManager.shared.hideToast() }

        let first = await routeDirectly(app, route, to: bolt11)
        XCTAssertEqual(first, .direct)
        XCTAssertNil(app.lnurlPayData)

        let second = await routeDirectly(app, app.paykitRoute ?? route, to: lnurl, amountSats: 4000)
        XCTAssertEqual(second, .direct)
        XCTAssertEqual(app.lnurlPayData?.uri, lnurl.value)
        XCTAssertFalse(app.validateRoutedLnurlAmount(amountSats: 4000), "the restored LNURL's maximum must stop Confirm")
        let toast = ToastWindowManager.shared.currentToast
        XCTAssertEqual(toast?.accessibilityIdentifier, "LnurlPayAmountTooHighToast")
        XCTAssertEqual(toast?.title, t("wallet__lnurl_pay__error_max__title"))
        XCTAssertEqual(toast?.description, t("wallet__lnurl_pay__error_max__description"))
    }

    @MainActor
    private func openLightningContact(
        lnurlMinSendableMsats: UInt64 = 1000,
        lnurlMaxSendableMsats: UInt64 = 100_000_000
    ) -> (AppViewModel, PaykitRouteUi, PaykitEndpoint, PaykitEndpoint) {
        snapshotAppDefaultsDomain()
        let app = AppViewModel()
        let bolt11 = PaykitEndpoint(
            methodId: PaykitBitcoin.lightningBolt11,
            value: "lnbcrt1contactreroute"
        )
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: bolt11.value,
            paymentHash: Data(),
            amountSatoshis: 0,
            timestampSeconds: 1,
            expirySeconds: 3600,
            isExpired: false,
            description: nil,
            networkType: .regtest,
            payeeNodeId: nil
        )
        app.lnurlPayData = LnurlPayData(
            uri: lightning.value,
            callback: "https://example.com/pay",
            minSendable: lnurlMinSendableMsats,
            maxSendable: lnurlMaxSendableMsats,
            metadataStr: "[]",
            commentAllowed: nil,
            allowsNostr: false,
            nostrPubkey: nil
        )
        app.selectedWalletToPayFrom = .lightning
        return (app, PaykitRouteUi(endpoints: [bolt11, lightning], offersSparkLeg: false), bolt11, lightning)
    }

    @MainActor
    private func routeDirectly(
        _ app: AppViewModel,
        _ route: PaykitRouteUi,
        to endpoint: PaykitEndpoint,
        amountSats: UInt64 = 2000
    ) async -> PaykitRouteOutcome {
        await app.routeContactPayment(
            route,
            amountSats: amountSats,
            source: .spending,
            lightningSpendableSats: 50000,
            onchainSpendableSats: 0,
            request: nil
        ) { _, _, _, _, _ in .direct(endpoint: endpoint) }
    }

    func testSourceSwitchOnConfirmReroutesOnlyWhenTheLegNoLongerFits() throws {
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [Self.destination("btc-regtest-p2wpkh", onchain.value)]
        )
        let offered = try XCTUnwrap(PaykitRouteService.routeUi(for: context, canRouteThroughSpark: true))
        var routed = offered
        routed.serviceLeg = sparkLeg(amountSats: 20000, feeSats: 2190)

        XCTAssertTrue(SendConfirmationView.sourceSwitchNeedsReroute(route: routed, walletType: .onchain))
        XCTAssertFalse(SendConfirmationView.sourceSwitchNeedsReroute(route: routed, walletType: .lightning))
        XCTAssertTrue(SendConfirmationView.sourceSwitchNeedsReroute(route: offered, walletType: .lightning))
        XCTAssertFalse(SendConfirmationView.sourceSwitchNeedsReroute(route: offered, walletType: .onchain))
        XCTAssertFalse(SendConfirmationView.sourceSwitchNeedsReroute(route: nil, walletType: .onchain))
    }

    func testADirectLnurlPickOnConfirmPaysOnTheLnurlConfirm() {
        XCTAssertTrue(SendConfirmationView.reroutePaysLnurl(outcome: .direct, walletType: .lightning, hasInvoice: false, hasLnurl: true))
        XCTAssertFalse(SendConfirmationView.reroutePaysLnurl(outcome: .direct, walletType: .lightning, hasInvoice: true, hasLnurl: true))
        XCTAssertFalse(SendConfirmationView.reroutePaysLnurl(outcome: .leg, walletType: .lightning, hasInvoice: false, hasLnurl: true))
        XCTAssertFalse(SendConfirmationView.reroutePaysLnurl(outcome: .direct, walletType: .onchain, hasInvoice: false, hasLnurl: true))
    }

    /// A mixed contact paid directly from Savings keeps its decoded Lightning payment, so a switch to Spending must still
    /// ask the router: over Lightning's limit only a Spark withdrawal pays it.
    func testSourceSwitchToSpendingReroutesAMixedContactRoutedDirectFromSavings() {
        let route = PaykitRouteUi(endpoints: [lightning, onchain], offersSparkLeg: true)

        XCTAssertTrue(SendConfirmationView.sourceSwitchNeedsReroute(route: route, walletType: .lightning))
    }

    func testASparkRoutedConfirmCanMoveToAnotherSource() throws {
        let context = ContactPaymentContext(
            publicKey: "contact",
            destinations: [Self.destination("btc-regtest-p2wpkh", onchain.value)]
        )
        var routed = try XCTUnwrap(PaykitRouteService.routeUi(for: context, canRouteThroughSpark: true))
        routed.serviceLeg = sparkLeg(amountSats: 20000, feeSats: 2190)

        XCTAssertEqual(
            SendConfirmationView.fundingSources(hasLightningInvoice: false, hasOnchainInvoice: true, offersSparkLeg: true, hardwareWalletIds: ["hw"]),
            [.spending, .savings, .hardware(walletId: "hw")],
            "Confirm on a Spark leg still offers Savings and the hardware wallet"
        )
        // The router never runs for a hardware wallet, so its pick drops the leg for the on-chain send it signs.
        XCTAssertNil(SendConfirmationView.route(routed, afterSelecting: .hardware(walletId: "hw"))?.serviceLeg)
        XCTAssertEqual(SendConfirmationView.route(routed, afterSelecting: .hardware(walletId: "hw"))?.endpoints, routed.endpoints)
        // Savings and Spending ask the router again, which settles the leg.
        XCTAssertEqual(SendConfirmationView.route(routed, afterSelecting: .savings), routed)
        XCTAssertEqual(SendConfirmationView.route(routed, afterSelecting: .spending), routed)
        XCTAssertNil(SendConfirmationView.route(nil, afterSelecting: .hardware(walletId: "hw")))
    }

    func testTheFromControlStaysSwitchableOnASparkRoute() {
        let sources = SendConfirmationView.fundingSources(
            hasLightningInvoice: false,
            hasOnchainInvoice: true,
            offersSparkLeg: true,
            hardwareWalletIds: []
        )

        let control = SendConfirmationView.sparkRouteFromControl(canSwitchFundingSource: sources.count > 1)

        XCTAssertTrue(control.isSwitchable, "After picking Spark, FROM still moves a fixed request to Savings")
        XCTAssertEqual(control.titleKey, "wallet__spending__title")
    }

    /// The code's address asks for 20,000 sats, its invoice for 3,000.
    @MainActor
    func testATapOnFromGoesOnToASourceThatHoldsWhatItWouldPay() {
        snapshotAppDefaultsDomain()
        let (app, wallet) = codeOnSpending(invoiceSats: 3000, onchainSats: 20000)
        let (small, large) = (SendFundingSource.hardware(walletId: "small"), SendFundingSource.hardware(walletId: "large"))
        var hardwareSats: [String: UInt64] = ["small": 10000, "large": 50000]
        func next(after current: SendFundingSource = .spending, savings: Int, hasSavingsFailed: Bool = false) -> SendFundingSource? {
            wallet.spendableOnchainBalanceSats = savings
            return SendConfirmationView.nextFundingSource(
                after: current, in: [.spending, .savings, small, large], app: app, wallet: wallet, hasSavingsFailed: hasSavingsFailed,
                hardwareBalanceSats: { hardwareSats[$0] ?? 0 }
            )
        }
        wallet.hasSyncedOnchainSinceStart = true
        wallet.maxSendLightningSats = 3000

        XCTAssertEqual(next(savings: 30000), .savings)
        XCTAssertEqual(next(savings: 5000), large)
        XCTAssertEqual(next(savings: 20000, hasSavingsFailed: true), large, "Savings holds the amount, but could not be prepared")
        XCTAssertEqual(next(after: .savings, savings: 30000), large)
        XCTAssertEqual(next(after: large, savings: 30000), .spending)
        wallet.maxSendLightningSats = 2999
        XCTAssertEqual(next(after: large, savings: 30000), .savings, "Spending holds less than the invoice asks for")

        wallet.hasSyncedOnchainSinceStart = false
        XCTAssertEqual(next(savings: 5000), .savings, "A deposit can still show up")

        wallet.hasSyncedOnchainSinceStart = true
        hardwareSats = [:]
        XCTAssertEqual(next(savings: 5000), .savings, "Savings says what is wrong where nothing else can pay")
        wallet.hasSyncedOnchainSinceStart = false
    }

    func testARefusedRerouteOnConfirmKeepsTheSwipeOffUntilAnotherSourceIsPicked() {
        let refused = SendConfirmationView.refusedRouteSource(after: .refused, on: .lightning, previous: nil)

        XCTAssertEqual(refused, .lightning)
        XCTAssertTrue(SendConfirmationView.isSwipeDisabled(
            walletType: .lightning,
            isHardwarePayment: false,
            isHardwareConfirmationUnavailable: false,
            feeRate: 5,
            isRouteRefused: refused == .lightning
        ), "a refused route must keep the swipe off, so no private list is consumed for it")
        XCTAssertFalse(SendConfirmationView.isSwipeDisabled(
            walletType: .onchain,
            isHardwarePayment: false,
            isHardwareConfirmationUnavailable: false,
            feeRate: 5,
            isRouteRefused: refused == .onchain
        ), "switching back to Savings pays the contact again")
        XCTAssertNil(SendConfirmationView.refusedRouteSource(after: .leg, on: .lightning, previous: refused))
    }

    func testALateRerouteOutcomeKeepsAnotherSourcesRefusal() {
        XCTAssertEqual(SendConfirmationView.refusedRouteSource(after: .direct, on: .onchain, previous: .lightning), .lightning)
        XCTAssertEqual(SendConfirmationView.refusedRouteSource(after: .refused, on: .onchain, previous: .lightning), .onchain)
    }

    func testOnchainRequestStartsOnSpendingWhenSavingsCantCoverIt() {
        // Savings 5,000 can't cover a 20,000 request, so Spending (Spark 50,000) pays it through the leg.
        XCTAssertTrue(SendConfirmationView.requestStartsOnSpending(savingsSendableSats: 5000, amountSats: 20000, offersSparkLeg: true))
        XCTAssertFalse(SendConfirmationView.requestStartsOnSpending(savingsSendableSats: 48000, amountSats: 20000, offersSparkLeg: true))
        XCTAssertFalse(
            SendConfirmationView.requestStartsOnSpending(savingsSendableSats: 5000, amountSats: 20000, offersSparkLeg: false),
            "Without a Spark leg the request stays on Savings"
        )
    }

    func testConfirmOffersSpendingWhileASparkLegCanCarryAnOnchainRequest() {
        // Savings covers the request, so its Confirm opens on Savings; Spending through Spark is still a source.
        XCTAssertEqual(
            SendConfirmationView.fundingSources(hasLightningInvoice: false, hasOnchainInvoice: true, offersSparkLeg: true, hardwareWalletIds: []),
            [.spending, .savings]
        )
        // Savings is short, so the request opens on Spending, which must be in the list to switch back to.
        XCTAssertEqual(
            SendConfirmationView.fundingSources(hasLightningInvoice: false, hasOnchainInvoice: true, offersSparkLeg: true, hardwareWalletIds: ["hw"]),
            [.spending, .savings, .hardware(walletId: "hw")]
        )
        XCTAssertEqual(
            SendConfirmationView.fundingSources(hasLightningInvoice: false, hasOnchainInvoice: true, offersSparkLeg: false, hardwareWalletIds: []),
            [.savings],
            "Without a Spark leg an on-chain request has no Spending source"
        )
        XCTAssertEqual(
            SendConfirmationView.fundingSources(hasLightningInvoice: true, hasOnchainInvoice: true, offersSparkLeg: true, hardwareWalletIds: []),
            [.spending, .savings]
        )
    }

    @MainActor
    func testASparkLegIsRefusedWhileAnEarlierContactWithdrawalSettles() async {
        snapshotAppDefaultsDomain()
        SparkManager.pendingContactWithdrawal = SparkContactWithdrawal(
            address: "bcrt1qearlier",
            amountSats: 5000,
            contact: "earlier",
            startedAt: 1
        )
        let app = AppViewModel()
        defer { ToastWindowManager.shared.hideToast() }
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.selectedWalletToPayFrom = .lightning
        let onchain = onchain
        var quoted = false

        let outcome = await app.routeContactPayment(
            PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true),
            amountSats: 9000,
            source: .spending,
            lightningSpendableSats: 10000,
            onchainSpendableSats: 0,
            request: nil
        ) { route, amountSats, source, lightningSats, onchainSats in
            try await PaykitRouteService.route(
                route, amountSats: amountSats, source: source, lightningSpendableSats: lightningSats, onchainSpendableSats: onchainSats
            ) { _, amountSats in
                quoted = true
                return [ServiceRouteLeg(
                    service: SparkManager.routeService,
                    endpoint: onchain,
                    delivered: .sats(amountSats),
                    debit: .sats(amountSats + 300),
                    atomicity: "trusted",
                    validUntilUnix: 0
                )]
            }
        }

        XCTAssertEqual(outcome, .refused, "Spark takes one contact withdrawal at a time, so Confirm must not offer a second")
        XCTAssertFalse(quoted, "No Spark leg is quoted while the earlier withdrawal's journal is open")
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteSettlingToast")
    }

    @MainActor
    func testAShortBalanceNamesItselfBeforeASettlingWithdrawal() async {
        snapshotAppDefaultsDomain()
        SparkManager.pendingContactWithdrawal = SparkContactWithdrawal(
            address: "bcrt1qearlier",
            amountSats: 5000,
            contact: "earlier",
            startedAt: 1
        )
        let app = AppViewModel()
        defer { ToastWindowManager.shared.hideToast() }
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact")
        app.selectedWalletToPayFrom = .lightning

        let outcome = await app.routeContactPayment(
            PaykitRouteUi(endpoints: [onchain], offersSparkLeg: true),
            amountSats: 20000,
            source: .spending,
            lightningSpendableSats: 10000,
            onchainSpendableSats: 0,
            request: nil
        ) { route, amountSats, source, lightningSats, onchainSats in
            try await PaykitRouteService.route(
                route, amountSats: amountSats, source: source, lightningSpendableSats: lightningSats, onchainSpendableSats: onchainSats
            ) { _, _ in [] }
        }

        XCTAssertEqual(outcome, .refused)
        XCTAssertEqual(
            ToastWindowManager.shared.currentToast?.accessibilityIdentifier,
            "PaykitRouteBalanceToast",
            "No balance covers 20,000, whatever an earlier withdrawal does, as on Android"
        )
    }

    /// A contact names no amount, so each endpoint is priced by what the user enters.
    private static func destination(_ endpoint: String, _ payload: String, sats: UInt64 = 0) -> PaykitDestination {
        destination(endpoint, payload, amount: PaykitBitcoin.amount(sats: sats))
    }

    private static func destination(_ endpoint: String, _ payload: String, amount: Amount) -> PaykitDestination {
        PaykitDestination(appId: Data([4]), endpoint: endpoint, payload: payload, payloadHash: Data([5]), amount: amount)
    }

    private static func request(_ amount: Amount) -> PaykitIncomingRequest {
        PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: amount, paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open, held: nil,
                manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "contact"
        )
    }
}
