@testable import Bitkit
import BitkitCore
import Combine
import LDKNode
import Paykit
import SwiftUI
import XCTest

@MainActor
final class SendConfirmationLifecycleTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try Keychain.deleteAllRetainedHwSends()
        // The screens read the app's own source, which knows no wallet in a test
        let readiness = OnchainReadinessSource.shared.current
        addTeardownBlock { @MainActor in OnchainReadinessSource.shared.current = readiness }
        OnchainReadinessSource.shared.current = .ready
    }

    func testFixedLightningReviewUsesInvoiceAmountAfterEditingAnotherFundingSource() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let app = AppViewModel()
        let wallet = WalletViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "test-invoice", paymentHash: Data(), amountSatoshis: 10000,
            timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 1000
        let window = host(app: app, wallet: wallet, sheets: sheets, path: .constant([]))
        defer { close(window) }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(wallet.sendAmountSats, 10000)
    }

    func testASparkFundedOnchainRequestKeepsItsOnchainPriceOnSpending() throws {
        snapshotAppDefaultsDomain()
        let request = try onchainRequest(rates: [
            ConversionRate(asset: "btc", value: "0.000002188"),
            ConversionRate(asset: "btc-lightning", value: "0.00002"),
        ])
        let app = AppViewModel()
        app.scannedOnchainInvoice = invoice
        let onchainTerms = try request.payment(using: app.paykitPaymentMethod)

        // Spending funds the Spark leg, which still pays the request's on-chain endpoint.
        app.selectedWalletToPayFrom = .lightning

        XCTAssertEqual(try request.payment(using: app.paykitPaymentMethod), onchainTerms)
    }

    func testASparkLegIgnoresTheUnselectedLnurlsPrice() throws {
        snapshotAppDefaultsDomain()
        let request = try onchainRequest(acceptsLightning: true, rates: [
            ConversionRate(asset: "btc", value: "0.000002188"),
            ConversionRate(asset: "btc-lightning", value: "0.00002"),
        ])
        let app = AppViewModel()
        app.scannedOnchainInvoice = invoice
        let onchainTerms = try request.payment(using: app.paykitPaymentMethod)
        let endpoint = PaykitEndpoint(methodId: PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue, value: invoice.address)
        app.lnurlPayData = LnurlPayData(
            uri: "lnurl1contact", callback: "https://example.com/callback", minSendable: 5_000_000, maxSendable: 100_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        app.paykitRoute = PaykitRouteUi(
            endpoints: [endpoint],
            offersSparkLeg: true,
            serviceLeg: ServiceRouteLeg(
                service: SparkManager.routeService, endpoint: endpoint, delivered: .sats(5000), debit: .sats(5300),
                atomicity: "trusted", validUntilUnix: 0
            )
        )

        app.selectedWalletToPayFrom = .lightning

        XCTAssertEqual(try request.payment(using: app.paykitPaymentMethod), onchainTerms, "The leg pays the on-chain endpoint")
    }

    func testQuotedWalletSwitchRebindsAmountOnConfirmation() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let request = try onchainRequest(acceptsLightning: true, rates: [
            ConversionRate(asset: "btc", value: "0.000002188"),
            ConversionRate(asset: "btc-lightning", value: "0.00002"),
        ])
        let wallet = ControlledSendWallet(operation: .selection)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "test-invoice", paymentHash: Data(), amountSatoshis: 0,
            timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.selectedWalletToPayFrom = .lightning
        app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
        app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
        wallet.sendAmountSats = app.paykitReviewedAmount?.atomic
        wallet.selectedFeeRateSatsPerVByte = 2
        SettingsViewModel.shared.coinSelectionMethod = .autopilot
        var path: [SendRoute] = []
        let window = host(app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }))
        defer { close(window) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.sendAmountSats, 5000)

        app.selectedWalletToPayFrom = .onchain
        await fulfillment(of: [wallet.started], timeout: 3)
        XCTAssertTrue(path.isEmpty)
        XCTAssertEqual(wallet.sendAmountSats, 547)
        XCTAssertEqual(app.paykitPaymentTerms, try request.payment(using: app.paykitPaymentMethod))
        XCTAssertEqual(app.paykitReviewedAmount, app.paykitPaymentTerms?.amount)
        wallet.resume()
        await fulfillment(of: [wallet.finished], timeout: 3)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(path.isEmpty)

        app.selectedWalletToPayFrom = .lightning
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(path.isEmpty)
        XCTAssertEqual(wallet.sendAmountSats, 5000)
        XCTAssertEqual(app.paykitPaymentTerms, try request.payment(using: app.paykitPaymentMethod))
        XCTAssertEqual(app.paykitReviewedAmount, app.paykitPaymentTerms?.amount)
        XCTAssertEqual(wallet.routingAmounts.last, 5000)
    }

    func testQuotedWalletSwitchRequiresReviewForUnavailableExpiredOrBelowMinimumTerms() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for failure in ["unreviewed", "unavailable", "expired", "lightningMinimum", "onchainMinimum"] {
            let request = try onchainRequest(acceptsLightning: true)
            let wallet = ControlledSendWallet(operation: .fee)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.lnurlPayData = LnurlPayData(
                uri: "https://example.com/pay", callback: "https://example.com/callback",
                minSendable: 1_000_000, maxSendable: 100_000_000,
                metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
            app.selectedWalletToPayFrom = failure == "onchainMinimum" ? .lightning : .onchain
            app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
            app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
            wallet.sendAmountSats = app.paykitReviewedAmount?.atomic
            if failure == "unreviewed" {
                app.paykitPaymentTerms = nil
                app.paykitReviewedAmount = nil
            }
            let navigation = SendConfirmationTestNavigation()
            navigation.path = []
            let window = host(
                app: app, wallet: wallet, sheets: sheets,
                path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation, confirmationIsRoot: true
            )
            defer { close(window) }
            try await Task.sleep(for: .milliseconds(100))
            if failure != "unreviewed" {
                XCTAssertTrue(navigation.path.isEmpty)

                var rates = [ConversionRate(asset: "btc-regtest", value: failure == "onchainMinimum" ? "0.000002184" : "0.00001")]
                if failure != "unavailable" {
                    rates.append(ConversionRate(asset: "btc-lightning", value: failure == "lightningMinimum" ? "0.000001" : "0.00002"))
                }
                let changed = try onchainRequest(
                    acceptsLightning: true, rates: rates,
                    deadline: failure == "expired" ? .at(timestamp: "2000-01-01T00:00:00Z") : nil
                )
                app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: changed)
                app.selectedWalletToPayFrom = failure == "onchainMinimum" ? .onchain : .lightning
                try await Task.sleep(for: .milliseconds(100))
            }

            XCTAssertEqual(navigation.path, [.amount], failure)
            XCTAssertNil(app.paykitPaymentTerms, failure)
            XCTAssertNil(app.paykitReviewedAmount, failure)
            if failure == "onchainMinimum" {
                XCTAssertEqual(wallet.preparationCount, 0, failure)
            } else {
                XCTAssertTrue(wallet.routingAmounts.isEmpty, failure)
            }
            navigation.path.removeLast()
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(navigation.path.isEmpty, "Back must not reopen Amount: " + failure)
            XCTAssertNil(sheets.activeSheetConfiguration, "Back must close the fallback review: " + failure)
        }
    }

    func testDirectQuotedOnchainReviewPreparesSavedCoinSelection() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let request = try onchainRequest()
        for (manual, fails, retryRate) in [
            (false, false, false), (true, false, false), (false, true, false), (true, true, false), (false, false, true),
        ] {
            let wallet = ControlledSendWallet(operation: manual ? .manualUtxos : .selection, fails: fails)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
            app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
            wallet.sendAmountSats = app.paykitPaymentTerms?.amount.atomic
            wallet.selectedFeeRateSatsPerVByte = retryRate ? nil : 2
            if retryRate {
                try? await wallet.loadFeeRateWithRetry(speed: .normal, retryDelay: .milliseconds(1), fetch: { _ in
                    throw Bitkit.AppError(message: "Fee unavailable", debugMessage: nil)
                })
            }
            SettingsViewModel.shared.coinSelectionMethod = manual ? .manual : .autopilot
            SettingsViewModel.shared.coinSelectionAlgorithm = .largestFirst
            let setup = SendConfirmationTestSetup()
            let navigation = SendConfirmationTestNavigation()
            let window = host(
                app: app, wallet: wallet, sheets: sheets,
                path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation, setup: setup
            )
            defer {
                close(window)
                ToastWindowManager.shared.hideToast()
            }
            try await navigation.waitForAppearance(.confirm)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(wallet.preparationCount, 0)
            setup.isPending = false
            if retryRate {
                try await navigation.waitForAppearance(.confirm)
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(wallet.preparationCount, 0)
                XCTAssertEqual(navigation.path, [.confirm])
                try await wallet.loadFeeRateWithRetry(speed: .normal, fetch: { _ in
                    wallet.selectedFeeRateSatsPerVByte = 2
                })
            }
            await fulfillment(of: [wallet.started], timeout: 3)
            wallet.resume()
            await fulfillment(of: [wallet.finished], timeout: 3)
            try await Task.sleep(for: .milliseconds(100))

            XCTAssertEqual(wallet.sendAmountSats, 2500)
            XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
            XCTAssertEqual(navigation.path, fails ? [.amount] : manual ? [.confirm, .utxoSelection] : [.confirm])
            if !manual {
                XCTAssertEqual(wallet.selectedAlgorithm, .largestFirst)
                XCTAssertEqual(wallet.selectedUtxos != nil, !fails)
                XCTAssertEqual(wallet.feeUtxos != nil, !fails)
            }
        }
    }

    func testRequestHardwareFundingWaitsForSetupBeforePreparingCoins() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for (manual, quoted) in [(false, false), (true, false), (false, true), (true, true)] {
            let request = try onchainRequest(isQuoted: quoted)
            let wallet = ControlledSendWallet(operation: manual ? .manualUtxos : .selection, fails: !manual)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
            app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
            wallet.sendAmountSats = app.paykitPaymentTerms?.amount.atomic
            SettingsViewModel.shared.coinSelectionMethod = manual ? .manual : .autopilot
            let funding = MockHwFunding()
            let connecting = MockHwConnecting()
            let hwSend = HwSendCoordinator(signerFactory: { _, address, rate in
                HwFundingSigner(funding: funding, connecting: connecting, feeRateProvider: { rate },
                                addressProvider: { address }, timeouts: (5, 5, 5))
            }, retainedSends: .inMemory())
            let setup = SendConfirmationTestSetup()
            let navigation = SendConfirmationTestNavigation()
            navigation.path = []
            let window = host(
                app: app, wallet: wallet, sheets: sheets,
                path: Binding(get: { navigation.path }, set: { navigation.path = $0 }),
                navigation: navigation, setup: setup, confirmationIsRoot: true, hwSend: hwSend
            )
            defer { close(window); wallet.resume(); ToastWindowManager.shared.hideToast() }
            try await navigation.waitForAppearance(.confirm)
            wallet.selectedFeeRateSatsPerVByte = 2
            try await Task.sleep(for: .milliseconds(150))
            // Finish any premature Savings operation so its navigation effect is observable.
            wallet.resume()
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(wallet.preparationCount, 0, "Funding selection is still pending")
            XCTAssertTrue(navigation.path.isEmpty, "Pending hardware funding must not open Amount or the Savings picker")

            hwSend.selectWallet("trezor:test-wallet", initialAvailableSats: 999_890)
            setup.isPending = false
            let deadline = ContinuousClock.now + .seconds(3)
            while hwSend.previewFeeSats == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(hwSend.previewFeeSats, 141)
            XCTAssertTrue(navigation.path.isEmpty)
            XCTAssertEqual(wallet.preparationCount, 0)
            XCTAssertEqual(app.paykitReviewedAmount, app.paykitPaymentTerms?.amount)
            XCTAssertEqual(funding.estimateCalls.last?.sats, wallet.sendAmountSats)
            XCTAssertEqual(funding.signCalls, 0)
            XCTAssertEqual(funding.broadcastCalls, 0)
            XCTAssertTrue(setup.pinChecks.isEmpty)
        }
    }

    func testCoinPreparationFailureBackClosesUnreviewedConfirmationRoot() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for (manual, quoted, reviewAgain) in [(false, true, false), (true, true, false), (false, false, false), (false, true, true)] {
            let request = try onchainRequest(isQuoted: quoted)
            let wallet = ControlledSendWallet(operation: manual ? .manualUtxos : .selection, fails: true)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
            app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
            wallet.sendAmountSats = app.paykitPaymentTerms?.amount.atomic
            wallet.selectedFeeRateSatsPerVByte = 2
            SettingsViewModel.shared.coinSelectionMethod = manual ? .manual : .autopilot
            let navigation = SendConfirmationTestNavigation()
            navigation.path = []
            let window = host(
                app: app, wallet: wallet, sheets: sheets,
                path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation, confirmationIsRoot: true
            )
            defer {
                close(window)
                ToastWindowManager.shared.hideToast()
            }
            await fulfillment(of: [wallet.started], timeout: 3)
            wallet.resume()
            await fulfillment(of: [wallet.finished], timeout: 3)
            try await navigation.waitForAppearance(.amount)
            XCTAssertEqual(navigation.path, [.amount])
            XCTAssertNotNil(sheets.activeSheetConfiguration)
            XCTAssertNil(wallet.selectedUtxos)
            XCTAssertNil(app.paykitPaymentTerms)
            XCTAssertNil(app.paykitReviewedAmount)
            let preparationsBeforeBack = wallet.preparationCount

            guard navigation.path.last == .amount else { continue }
            if reviewAgain {
                app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
                app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
                wallet.selectedUtxos = []
            }
            navigation.path.removeLast()
            try await Task.sleep(for: .milliseconds(500))

            XCTAssertTrue(navigation.path.isEmpty, "Back must not reopen Amount after failed coin preparation")
            XCTAssertNil(sheets.activeSheetConfiguration,
                         "Binding terms without a successful Continue must not revive the failed confirmation")
            XCTAssertEqual(wallet.preparationCount, preparationsBeforeBack, "Back must not retry coin preparation")
            XCTAssertEqual(wallet.successfulCoinPreparations, 0)
        }
    }

    func testRequestFeeFailureAfterCoinSelectionReturnsToAmountReview() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for (quoted, reboundTerms) in [(false, false), (true, false), (false, true), (true, true)] {
            let request = try onchainRequest(isQuoted: quoted)
            let wallet = ControlledSendWallet(operation: .selection, failsFeeCalculation: true)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
            app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
            wallet.sendAmountSats = app.paykitPaymentTerms?.amount.atomic
            wallet.selectedFeeRateSatsPerVByte = 2
            SettingsViewModel.shared.coinSelectionMethod = .autopilot
            let navigation = SendConfirmationTestNavigation()
            navigation.path = []
            let window = host(
                app: app, wallet: wallet, sheets: sheets,
                path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation, confirmationIsRoot: true
            )
            defer {
                close(window)
                ToastWindowManager.shared.hideToast()
            }
            await fulfillment(of: [wallet.started], timeout: 3)
            wallet.resume()
            await fulfillment(of: [wallet.finished], timeout: 3)
            try await navigation.waitForAppearance(.amount)

            XCTAssertEqual(wallet.successfulCoinPreparations, 1)
            XCTAssertNotNil(wallet.selectedUtxos)
            XCTAssertEqual(wallet.feeUtxos, wallet.selectedUtxos)
            XCTAssertEqual(navigation.path, [.amount])
            XCTAssertNil(app.paykitPaymentTerms)
            XCTAssertNil(app.paykitReviewedAmount)
            XCTAssertNotNil(sheets.activeSheetConfiguration)
            let preparationsBeforeBack = wallet.preparationCount

            guard navigation.path.last == .amount else { continue }
            if reboundTerms {
                // Amount binds terms before coin selection can fail or reject insufficient funds.
                app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
                app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
            }
            navigation.path.removeLast()
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(navigation.path.isEmpty)
            XCTAssertNil(sheets.activeSheetConfiguration, "Rebound terms alone must not revive a confirmation whose fee failed")
            XCTAssertEqual(wallet.preparationCount, preparationsBeforeBack)
        }
    }

    func testOrdinaryAmountContinuationPreservesConfirmationRoot() {
        let flow = SendPresentationState(initialRoute: .confirm)
        flow.navigationPath = [.amount]
        flow.amountNavigationPath.wrappedValue.append(.confirm)
        XCTAssertNil(flow.rootOverride)
        XCTAssertEqual(flow.navigationPath, [.amount, .confirm])
        if !flow.navigationPath.isEmpty {
            flow.navigationPath.removeLast()
        }
        XCTAssertEqual(flow.navigationPath, [.amount])
        if !flow.navigationPath.isEmpty {
            flow.navigationPath.removeLast()
        }
        XCTAssertEqual(flow.rootOverride ?? flow.rootRoute, .confirm)
    }

    func testManualRequestFeeFailureBackClosesConfirmationRoot() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let request = try onchainRequest()
        let wallet = ControlledSendWallet(operation: .manualUtxos, failsFeeCalculation: true)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .onchain
        app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
        app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
        wallet.sendAmountSats = app.paykitReviewedAmount?.atomic
        wallet.selectedFeeRateSatsPerVByte = 2
        SettingsViewModel.shared.coinSelectionMethod = .manual
        let navigation = SendConfirmationTestNavigation()
        navigation.path = []
        let window = host(
            app: app, wallet: wallet, sheets: sheets,
            path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation, confirmationIsRoot: true
        )
        defer { close(window); wallet.resume(); ToastWindowManager.shared.hideToast() }
        await fulfillment(of: [wallet.started], timeout: 3)
        wallet.resume()
        await fulfillment(of: [wallet.finished], timeout: 3)
        try await navigation.waitForAppearance(.utxoSelection)
        // The picker permits coins covering the amount before the fee is calculated.
        wallet.selectedUtxos = try [OnchainUtxo(
            outpoint: OnchainOutpoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: XCTUnwrap(wallet.sendAmountSats)
        )]
        navigation.path.append(.confirm)
        try await navigation.waitForAppearance(.amount)
        XCTAssertEqual(navigation.path, [.amount])
        XCTAssertNil(app.paykitPaymentTerms)
        let preparationsBeforeBack = wallet.preparationCount
        navigation.path.removeLast()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(navigation.path.isEmpty, "Back must not push Amount again after the child confirmation fails")
        XCTAssertNil(sheets.activeSheetConfiguration)
        XCTAssertEqual(wallet.preparationCount, preparationsBeforeBack)
    }

    func testRequestFeeFailureRetryKeepsOneConfirmation() async throws {
        snapshotAppDefaultsDomain()
        SettingsViewModel.shared.usdtPreference = .disabled
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let request = try onchainRequest(acceptsLightning: true)
        let wallet = ControlledSendWallet(operation: .selection, failsFeeCalculation: true)
        wallet.coins = [OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: 10000)]
        wallet.spendableOnchainBalanceSats = 10000
        wallet.maxSendLightningSats = 10000
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "test-invoice", paymentHash: Data(), amountSatoshis: 0,
            timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.selectedWalletToPayFrom = .onchain
        app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
        app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
        wallet.sendAmountSats = app.paykitReviewedAmount?.atomic
        wallet.selectedFeeRateSatsPerVByte = 2
        SettingsViewModel.shared.coinSelectionMethod = .autopilot
        let navigation = SendConfirmationTestNavigation()
        navigation.path = []
        let window = host(
            app: app, wallet: wallet, sheets: sheets,
            path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation, confirmationIsRoot: true,
            includesAmountScreen: true
        )
        defer {
            close(window)
            ToastWindowManager.shared.hideToast()
        }
        await fulfillment(of: [wallet.started], timeout: 3)
        wallet.resume()
        await fulfillment(of: [wallet.finished], timeout: 3)
        try await navigation.waitForAppearance(.amount)
        XCTAssertNil(app.paykitPaymentTerms)
        XCTAssertNil(app.paykitReviewedAmount)

        wallet.failsFeeCalculation = false
        ToastWindowManager.shared.hideToast()
        // Replay the Amount continuation at the same navigation binding used by the real screen.
        app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
        app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
        wallet.sendAmountSats = app.paykitReviewedAmount?.atomic
        try await wallet.setUtxoSelection(coinSelectionAlgorythm: SettingsViewModel.shared.coinSelectionAlgorithm)
        navigation.flow.amountNavigationPath.wrappedValue.append(.confirm)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(app.paykitReviewedAmount, try request.payment(using: app.paykitPaymentMethod).amount)
        XCTAssertEqual(wallet.sendAmountSats, app.paykitReviewedAmount?.atomic)

        app.selectedWalletToPayFrom = .lightning
        try await Task.sleep(for: .milliseconds(300))
        let preparationsBeforeSwitch = wallet.successfulCoinPreparations
        app.selectedWalletToPayFrom = .onchain
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(wallet.successfulCoinPreparations, preparationsBeforeSwitch + 1,
                       "Only the visible confirmation may prepare the switched wallet")
        XCTAssertEqual(app.paykitReviewedAmount, try request.payment(using: app.paykitPaymentMethod).amount)
        XCTAssertEqual(wallet.sendAmountSats, app.paykitReviewedAmount?.atomic)
        XCTAssertEqual(wallet.feeUtxos, wallet.selectedUtxos)

        guard !navigation.path.isEmpty else { XCTFail("Retry confirmation must have an Amount back destination"); return }
        navigation.path.removeLast()
        try await navigation.waitForAppearance(.amount)
        XCTAssertTrue(navigation.path.isEmpty, "Amount must be the root, with no failed confirmation underneath")
        XCTAssertNotNil(sheets.activeSheetConfiguration)
    }

    func testQuotedRequestManualPickerBackReturnsToConfirmation() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let request = try onchainRequest()
        let wallet = ControlledSendWallet(operation: .manualUtxos)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .onchain
        app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
        app.paykitPaymentTerms = try request.payment(using: app.paykitPaymentMethod)
        app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
        wallet.sendAmountSats = app.paykitPaymentTerms?.amount.atomic
        wallet.selectedFeeRateSatsPerVByte = 2
        SettingsViewModel.shared.coinSelectionMethod = .manual
        let navigation = SendConfirmationTestNavigation()
        navigation.path = []
        let window = host(
            app: app, wallet: wallet, sheets: sheets,
            path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation, confirmationIsRoot: true
        )
        defer {
            close(window)
            ToastWindowManager.shared.hideToast()
        }
        await fulfillment(of: [wallet.started], timeout: 3)
        wallet.resume()
        await fulfillment(of: [wallet.finished], timeout: 3)
        try await navigation.waitForAppearance(.utxoSelection)
        try await Task.sleep(for: .milliseconds(300))
        let loadsBeforeBack = wallet.preparationCount

        navigation.path.removeLast()
        try await navigation.waitForAppearance(.confirm)
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(navigation.path, [])
        XCTAssertEqual(wallet.preparationCount, loadsBeforeBack)
        XCTAssertNil(wallet.selectedUtxos)
        do {
            try await SendConfirmationView.requireManualCoinSelection(
                walletType: app.selectedWalletToPayFrom,
                isHardwarePayment: false,
                coinSelectionMethod: SettingsViewModel.shared.coinSelectionMethod,
                selectedUtxos: wallet.selectedUtxos
            ) {
                try await wallet.loadAvailableUtxos()
                navigation.path.append(.utxoSelection)
            }
            XCTFail("Missing coins must not continue to payment authorization")
        } catch is CancellationError {}
        try await navigation.waitForAppearance(.utxoSelection)
        let coins = [OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: 10000)]
        wallet.selectedUtxos = coins
        navigation.path.append(.confirm)
        try await navigation.waitForAppearance(.confirm)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(wallet.feeUtxos, coins)
        wallet.feeUtxos = nil

        navigation.path.removeLast()
        try await navigation.waitForAppearance(.utxoSelection)
        navigation.path.removeLast()
        try await navigation.waitForAppearance(.confirm)
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertEqual(navigation.path, [])
        XCTAssertEqual(wallet.feeUtxos, coins, "Returning to the original confirmation must calculate its fee for the selected coins")
    }

    func testSuspendedPreparationCannotChangeClosedOrReplacementSend() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for operation in [ControlledSendWallet.Operation.fee, .manualUtxos, .selection] {
            for (replacement, fails) in [(false, false), (true, true)] {
                let wallet = ControlledSendWallet(operation: operation, fails: fails)
                let app = AppViewModel()
                let sheets = SheetViewModel()
                sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
                app.scannedOnchainInvoice = invoice
                app.selectedWalletToPayFrom = .lightning
                wallet.sendAmountSats = 6007
                wallet.selectedFeeRateSatsPerVByte = operation == .fee ? nil : 2
                SettingsViewModel.shared.coinSelectionMethod = operation == .manualUtxos ? .manual : .autopilot
                var path: [SendRoute] = []
                var shownToasts: [Bitkit.Toast] = []
                let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0) }
                let window = host(app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }))
                defer {
                    close(window)
                    subscription.cancel()
                    ToastWindowManager.shared.hideToast()
                }
                try await Task.sleep(for: .milliseconds(100))
                app.selectedWalletToPayFrom = .onchain
                await fulfillment(of: [wallet.started], timeout: 3)

                app.resetSendState()
                wallet.resetSendState(speed: .normal)
                if replacement {
                    sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
                    app.scannedOnchainInvoice = invoice
                    wallet.sendAmountSats = 6007
                }
                wallet.resume()
                await fulfillment(of: [wallet.finished], timeout: 3)
                try await Task.sleep(for: .milliseconds(150))

                XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
                XCTAssertNil(wallet.selectedUtxos)
                XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
                XCTAssertTrue(path.isEmpty)
                XCTAssertTrue(shownToasts.isEmpty)
            }
        }
    }

    func testLeavingConfirmationCancelsSuspendedPreparation() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let wallet = ControlledSendWallet(operation: .fee)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        let window = host(app: app, wallet: wallet, sheets: sheets, path: .constant([]))
        defer { close(window) }
        try await Task.sleep(for: .milliseconds(100))
        app.selectedWalletToPayFrom = .onchain
        await fulfillment(of: [wallet.started], timeout: 3)
        window.rootViewController = UIHostingController(rootView: Color.black)
        try await Task.sleep(for: .milliseconds(100))
        wallet.resume()
        await fulfillment(of: [wallet.finished], timeout: 3)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(wallet.wasCancelled)
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
        XCTAssertNil(wallet.selectedUtxos)
    }

    func testActiveSwitchPreparesUtxosAndStillReportsGenuineErrors() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for operation in [ControlledSendWallet.Operation.fee, .manualUtxos, .selection] {
            for fails in [false, true] {
                let wallet = ControlledSendWallet(operation: operation, fails: fails)
                let app = AppViewModel()
                let sheets = SheetViewModel()
                sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
                app.scannedOnchainInvoice = invoice
                app.selectedWalletToPayFrom = .lightning
                wallet.sendAmountSats = 6007
                wallet.selectedFeeRateSatsPerVByte = operation == .fee ? nil : 2
                SettingsViewModel.shared.coinSelectionMethod = operation == .manualUtxos ? .manual : .autopilot
                var path: [SendRoute] = operation == .selection ? [.feeRate] : []
                ToastWindowManager.shared.hideToast()
                var shownToasts: [Bitkit.Toast] = []
                let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0) }
                let window = host(app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }))
                defer {
                    close(window)
                    subscription.cancel()
                    ToastWindowManager.shared.hideToast()
                }
                try await Task.sleep(for: .milliseconds(100))
                app.selectedWalletToPayFrom = .onchain
                path = []
                await fulfillment(of: [wallet.started], timeout: 3)
                wallet.resume()
                await fulfillment(of: [wallet.finished], timeout: 3)
                try await Task.sleep(for: .milliseconds(100))

                XCTAssertEqual(app.selectedWalletToPayFrom, fails ? .lightning : .onchain)
                XCTAssertEqual(shownToasts.isEmpty, !fails)
                XCTAssertEqual(path, !fails && operation == .manualUtxos ? [.utxoSelection] : [])
                if !fails, operation == .selection {
                    XCTAssertNotNil(wallet.selectedUtxos)
                }
            }
        }
    }

    func testRetiringConfirmationDoesNotPrepareAReplacementPresentation() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let app = AppViewModel()
        let wallet = WalletViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        FeeEstimatesManager().devOverrideFeeEstimates = true
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        ToastWindowManager.shared.hideToast()
        var shownToasts: [Bitkit.Toast] = []
        let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0) }
        let window = host(app: app, wallet: wallet, sheets: sheets, path: .constant([]))
        defer {
            close(window)
            subscription.cancel()
            ToastWindowManager.shared.hideToast()
        }
        try await Task.sleep(for: .milliseconds(100))

        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.selectedWalletToPayFrom = .onchain
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
        XCTAssertNil(wallet.selectedUtxos)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        XCTAssertEqual(wallet.sendAmountSats, 6007)
        XCTAssertTrue(shownToasts.isEmpty)
    }

    func testCustomFeeWalletSwitchSurvivesFeeScreenNavigation() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        FeeEstimatesManager().devOverrideFeeEstimates = true
        for operation in [ControlledSendWallet.Operation.manualUtxos, .selection] {
            let wallet = ControlledSendWallet(operation: operation)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .lightning
            wallet.sendAmountSats = 6007
            wallet.selectedFeeRateSatsPerVByte = 2
            SettingsViewModel.shared.coinSelectionMethod = operation == .manualUtxos ? .manual : .autopilot
            let navigation = SendConfirmationTestNavigation()
            let window = host(app: app, wallet: wallet, sheets: sheets,
                              path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation)
            defer { close(window) }
            try await navigation.waitForAppearance(.confirm)

            navigation.path.append(.feeRate)
            try await navigation.waitForAppearance(.feeRate)
            XCTAssertEqual(navigation.confirmationDisappearances, 1)
            navigation.path.append(.feeCustom)
            try await navigation.waitForAppearance(.feeCustom)
            wallet.selectedSpeed = .custom(satsPerVByte: 3)
            wallet.selectedFeeRateSatsPerVByte = 3
            app.selectedWalletToPayFrom = .onchain
            navigation.path.removeLast()
            try await navigation.waitForAppearance(.feeRate)
            XCTAssertEqual(wallet.preparationCount, 0)
            XCTAssertEqual(navigation.path, [.confirm, .feeRate])

            navigation.path.removeLast()
            await fulfillment(of: [wallet.started], timeout: 3)
            guard wallet.preparationCount > 0 else { continue }
            wallet.resume()
            await fulfillment(of: [wallet.finished, wallet.coinPrepared], timeout: 3)
            try await navigation.waitForAppearance(operation == .manualUtxos ? .utxoSelection : .confirm)

            XCTAssertEqual(wallet.successfulCoinPreparations, 1)
            XCTAssertEqual(wallet.preparationCount, wallet.wasCancelled ? 2 : 1)
            XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
            XCTAssertEqual(navigation.path, operation == .manualUtxos ? [.confirm, .utxoSelection] : [.confirm])
            if operation == .selection {
                XCTAssertNotNil(wallet.selectedUtxos)
            }
        }
    }

    func testCustomFeePendingWalletSwitchDoesNotSurviveSendTeardown() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for teardown in ["reset", "dismiss", "replace", "leaveFeeFlow"] {
            let wallet = ControlledSendWallet(operation: .manualUtxos)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .lightning
            wallet.sendAmountSats = 6007
            wallet.selectedFeeRateSatsPerVByte = 2
            SettingsViewModel.shared.coinSelectionMethod = .manual
            let navigation = SendConfirmationTestNavigation()
            let window = host(app: app, wallet: wallet, sheets: sheets,
                              path: Binding(get: { navigation.path }, set: { navigation.path = $0 }))
            defer { close(window) }
            try await Task.sleep(for: .milliseconds(100))
            navigation.path = [.confirm, .feeRate, .feeCustom]
            await Task.yield()
            try await Task.sleep(for: .milliseconds(100))
            app.selectedWalletToPayFrom = .onchain
            navigation.path.removeLast()
            await Task.yield()
            try await Task.sleep(for: .milliseconds(100))

            switch teardown {
            case "reset":
                app.resetSendState()
                wallet.resetSendState(speed: .normal)
            case "dismiss": sheets.activeSheetConfiguration = nil
            case "replace": sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            default: navigation.path = [.amount]
            }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(100))
            navigation.path = [.confirm]
            await Task.yield()
            try await Task.sleep(for: .milliseconds(150))

            XCTAssertEqual(wallet.preparationCount, 0, teardown)
            XCTAssertNil(wallet.selectedUtxos, teardown)
            XCTAssertEqual(navigation.path, [.confirm], teardown)
        }
    }

    func testPendingWalletSwitchResumesAfterTags() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        FeeEstimatesManager().devOverrideFeeEstimates = true
        for operation in [ControlledSendWallet.Operation.manualUtxos, .selection] {
            let wallet = ControlledSendWallet(operation: operation, suspendsResumedPreparation: true)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .lightning
            wallet.sendAmountSats = 6007
            wallet.selectedFeeRateSatsPerVByte = 2
            SettingsViewModel.shared.coinSelectionMethod = operation == .manualUtxos ? .manual : .autopilot
            let navigation = SendConfirmationTestNavigation()
            let window = host(app: app, wallet: wallet, sheets: sheets,
                              path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation)
            defer { close(window) }
            try await navigation.waitForAppearance(.confirm)
            try await Task.sleep(for: .milliseconds(100))
            app.selectedWalletToPayFrom = .onchain
            await fulfillment(of: [wallet.started], timeout: 3)

            navigation.path.append(.tag)
            try await navigation.waitForAppearance(.tag)
            wallet.resume()
            await fulfillment(of: [wallet.finished], timeout: 3)
            XCTAssertTrue(wallet.wasCancelled)
            XCTAssertNil(wallet.selectedUtxos)
            XCTAssertEqual(wallet.preparationCount, 1)
            XCTAssertEqual(navigation.path, [.confirm, .tag])

            // The resumed preparation waits until the pop back from tags has settled, so its push never overlaps that transition.
            navigation.path.removeLast()
            try await navigation.waitForAppearance(.confirm)
            await fulfillment(of: [wallet.resumedStarted], timeout: 3)
            XCTAssertEqual(wallet.preparationCount, 2)
            wallet.resume()
            await fulfillment(of: [wallet.coinPrepared], timeout: 3)
            try await navigation.waitForAppearance(operation == .manualUtxos ? .utxoSelection : .confirm)
            XCTAssertEqual(wallet.successfulCoinPreparations, 1)
            XCTAssertEqual(wallet.preparationCount, 2)
            XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
            XCTAssertEqual(navigation.path, operation == .manualUtxos ? [.confirm, .utxoSelection] : [.confirm])
            if operation == .selection {
                XCTAssertNotNil(wallet.selectedUtxos)
            }
        }
    }

    func testANewSpeedOnConfirmIsPricedWithTheCoinsItNeedsAndTheUsersCoinsStay() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        FeeEstimatesManager().devOverrideFeeEstimates = true
        let coins = [0, 1].map { OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "a", count: 64), vout: $0), valueSats: 6500) }
        for manual in [false, true] {
            SettingsViewModel.shared.coinSelectionMethod = manual ? .manual : .autopilot
            let wallet = ControlledSendWallet(operation: .fee)
            wallet.coinsAtRate = { $0 > 2 ? coins : [coins[0]] }
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
            if manual {
                wallet.selectedUtxos = [coins[0]]
            } else {
                try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound)
            }
            let navigation = SendConfirmationTestNavigation()
            let window = host(app: app, wallet: wallet, sheets: sheets,
                              path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation)
            defer { close(window) }
            try await navigation.waitForAppearance(.confirm)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(wallet.feeUtxos, [coins[0]])

            wallet.feeUtxos = nil
            wallet.selectedFeeRateSatsPerVByte = 9
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(wallet.feeUtxos, manual ? [coins[0]] : coins)
            XCTAssertEqual(wallet.selectedUtxos, manual ? [coins[0]] : coins)

            // A rate the selector finds no coins for is priced with those picked before
            wallet.coinsAtRate = { _ in throw OnchainSendAttemptError.retryUnavailable }
            wallet.feeUtxos = nil
            wallet.selectedFeeRateSatsPerVByte = 12
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(wallet.feeUtxos, manual ? [coins[0]] : coins)
        }
    }

    func testConfirmAsksForNoFeeUntilSavingsCanSendAndThenShowsItsOwn() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        SettingsViewModel.shared.coinSelectionMethod = .autopilot
        OnchainReadinessSource.shared.current = OnchainReadiness(state: .catchingUp)
        let coins = [OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 6500)]
        let wallet = ControlledSendWallet(operation: .fee)
        wallet.coinsAtRate = { _ in coins }
        wallet.savingsWaitLimit = .milliseconds(50)
        var calculations = 0
        wallet.whileCalculatingFee = { calculations += 1 }
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .onchain
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
        let navigation = SendConfirmationTestNavigation()
        let window = host(app: app, wallet: wallet, sheets: sheets,
                          path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation)
        defer { close(window) }
        try await navigation.waitForAppearance(.confirm)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(calculations, 0, "the wait reached its limit and savings still cannot send")
        XCTAssertNil(wallet.selectedUtxos)

        OnchainReadinessSource.shared.current = .ready
        await eventually("the fee is calculated without leaving Confirm") { calculations > 0 }
        XCTAssertEqual(wallet.feeUtxos, coins)
        XCTAssertEqual(navigation.path, [.confirm])
    }

    func testManualPickerBackReturnsToConfirmationAndAllowsSelectionAgain() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        FeeEstimatesManager().devOverrideFeeEstimates = true
        SettingsViewModel.shared.coinSelectionMethod = .manual
        let wallet = ControlledSendWallet(operation: .manualUtxos)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        wallet.selectedFeeRateSatsPerVByte = 2
        let navigation = SendConfirmationTestNavigation()
        let window = host(app: app, wallet: wallet, sheets: sheets,
                          path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation)
        defer { close(window) }
        try await navigation.waitForAppearance(.confirm)
        try await Task.sleep(for: .milliseconds(100))
        app.selectedWalletToPayFrom = .onchain
        await fulfillment(of: [wallet.started], timeout: 3)
        wallet.resume()
        await fulfillment(of: [wallet.finished], timeout: 3)
        try await navigation.waitForAppearance(.utxoSelection)

        for _ in 0 ..< 2 {
            navigation.path.removeLast()
            try await navigation.waitForAppearance(.confirm)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(navigation.path, [.confirm])
            XCTAssertNil(wallet.selectedUtxos)
            XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
            do {
                try await SendConfirmationView.requireManualCoinSelection(
                    walletType: app.selectedWalletToPayFrom,
                    isHardwarePayment: false,
                    coinSelectionMethod: SettingsViewModel.shared.coinSelectionMethod,
                    selectedUtxos: wallet.selectedUtxos
                ) {
                    try await wallet.loadAvailableUtxos()
                    navigation.path.append(.utxoSelection)
                }
                XCTFail("Returning without coins must not continue to payment authorization")
            } catch is CancellationError {}
            try await navigation.waitForAppearance(.utxoSelection)
            XCTAssertEqual(navigation.path, [.confirm, .utxoSelection])
        }
        XCTAssertEqual(wallet.preparationCount, 3)
        sheets.activeSheetConfiguration = nil
        app.resetSendState()
        wallet.resetSendState(speed: .normal)
        XCTAssertNil(wallet.selectedUtxos)
    }

    func testSuccessResetDoesNotPrepareOnchainSendWhileConfirmationIsMounted() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let app = AppViewModel()
        let wallet = WalletViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        FeeEstimatesManager().devOverrideFeeEstimates = true
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        var path: [SendRoute] = []
        ToastWindowManager.shared.hideToast()
        var shownToasts: [Bitkit.Toast] = []
        let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0) }
        let window = host(app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }))
        defer {
            close(window)
            subscription.cancel()
            ToastWindowManager.shared.hideToast()
        }
        try await Task.sleep(for: .milliseconds(150))

        path = [.success(paymentId: "synthetic-success")]
        sheets.activeSheetConfiguration = nil
        app.resetSendState()
        wallet.resetSendState(speed: .normal)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertNil(wallet.sendAmountSats)
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
        XCTAssertNil(wallet.selectedUtxos)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        XCTAssertEqual(path, [.success(paymentId: "synthetic-success")])
        XCTAssertTrue(shownToasts.isEmpty)
    }

    func testInitialPaymentStartsOnceWhenSetupFinishesBeforeWalletSwitch() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        settings.useBiometrics = false
        settings.coinSelectionMethod = .autopilot
        let wallet = ControlledSendWallet(operation: .selection)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkytest", isInitialSubscriptionPayment: true)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        wallet.selectedFeeRateSatsPerVByte = 2
        wallet.totalOnchainSats = 1_000_000
        let setup = SendConfirmationTestSetup()
        var path: [SendRoute] = []
        let window = host(
            app: app,
            wallet: wallet,
            sheets: sheets,
            path: Binding(get: { path }, set: { path = $0 }),
            setup: setup
        )
        defer { close(window) }
        try await Task.sleep(for: .milliseconds(100))

        app.selectedWalletToPayFrom = .onchain
        await fulfillment(of: [wallet.started], timeout: 3)
        setup.isPending = false
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(setup.pinChecks.isEmpty)

        wallet.resume()
        await fulfillment(of: [wallet.finished], timeout: 3)
        let deadline = ContinuousClock.now + .seconds(3)
        while setup.pinChecks.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(setup.pinChecks, [false], "The payment starts once and is not cancelled while it awaits the PIN")
    }

    func testRecreatedConfirmationDoesNotAuthorizeWhilePaymentIsSubmitting() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        settings.useBiometrics = false
        settings.coinSelectionMethod = .autopilot
        let app = AppViewModel()
        let wallet = WalletViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkytest", isInitialSubscriptionPayment: true)
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "test-invoice", paymentHash: Data(), amountSatoshis: 6007,
            timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        wallet.totalLightningSats = 1_000_000
        let setup = SendConfirmationTestSetup()
        setup.isPending = false
        var isSubmittingPayment = true
        var path: [SendRoute] = []

        for _ in 0 ..< 2 {
            let window = host(
                app: app,
                wallet: wallet,
                sheets: sheets,
                path: Binding(get: { path }, set: { path = $0 }),
                setup: setup,
                isSubmittingPayment: Binding(get: { isSubmittingPayment }, set: { isSubmittingPayment = $0 })
            )
            try await Task.sleep(for: .milliseconds(500))
            close(window)
        }

        XCTAssertTrue(setup.pinChecks.isEmpty, "Restoring an in-flight payment must not request authorization again")
        XCTAssertTrue(path.isEmpty, "Ignoring the duplicate entry must preserve the original payment's navigation")
        XCTAssertTrue(isSubmittingPayment, "The original payment owns the retained submission flag")
    }

    /// The app lock replaces Confirm while a swipe of it still waits. The first payment of a subscription stands in for the
    /// swipe of each Confirm, which a test can't make.
    func testASwipeOnAReplacedConfirmPaysOnceWhicheverWaitEndsFirst() async {
        for firstEndsFirst in [true, false] {
            let name = firstEndsFirst ? "the earlier swipe ends its wait first" : "the later swipe ends its wait first"
            let send = replacedConfirm()
            let waits = [Hold(), Hold()]
            var reads = 0
            send.wallet.whileReadingMaximum = {
                reads += 1
                if reads <= waits.count {
                    await waits[reads - 1].wait()
                }
            }
            let first = send.open()
            await eventually("\(name): the first swipe waits") { reads == 1 }
            close(first)
            let second = send.open()
            defer { close(second) }
            await eventually("\(name): the second swipe waits") { reads == 2 }

            waits[firstEndsFirst ? 0 : 1].release()
            await eventually("\(name): that swipe ends") { send.setup.endedRuns == 1 }
            XCTAssertEqual(send.wallet.payments.count, firstEndsFirst ? 0 : 1, "\(name): only the later swipe pays")
            waits[firstEndsFirst ? 1 : 0].release()
            await eventually("\(name): both swipes end") { send.setup.endedRuns == 2 }
            XCTAssertEqual(send.wallet.payments.count, 1, "\(name): one send, one payment")
            XCTAssertFalse(send.isSubmitting, name)
        }
    }

    func testASwipeThatPaysAlreadyKeepsTheSendOnAReplacedConfirm() async throws {
        let send = replacedConfirm()
        let broadcast = Hold()
        send.wallet.untilSent = { await broadcast.wait() }
        let first = send.open()
        await eventually("the first swipe pays") { send.wallet.payments.count == 1 }
        close(first)
        let second = send.open()
        defer { close(second) }
        XCTAssertNil(send.app.swipeOwner.begin(), "No other swipe of the send starts")
        try await Task.sleep(for: .milliseconds(500))
        broadcast.release()
        await eventually("the first swipe ends") { !send.isSubmitting }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(send.wallet.payments.count, 1)
        XCTAssertNotNil(send.app.swipeOwner.begin(), "A swipe that ended lets go of the send")
    }

    /// The lock alone takes nothing from the swipe that was made.
    func testAReplacedConfirmWithoutAnotherSwipeStillPaysOnce() async {
        let send = replacedConfirm()
        let wait = Hold()
        var reads = 0
        send.wallet.whileReadingMaximum = {
            reads += 1
            await wait.wait()
        }
        let first = send.open()
        await eventually("the swipe waits") { reads == 1 }
        close(first)
        send.setup.isPending = true
        let second = send.open()
        defer { close(second) }
        wait.release()
        // The new Confirm is held while this one pays, and reports its end too
        await eventually("the swipe ends") { send.setup.endedRuns >= 1 }
        XCTAssertEqual(send.wallet.payments.count, 1)
    }

    func testAPaymentChangedOnAReplacedConfirmIsNotPaidByTheEarlierSwipe() async throws {
        let changes: [(String, (ReplacedConfirm) -> Void)] = [
            ("amount", { $0.wallet.sendAmountSats = 7000 }),
            ("fee", { $0.wallet.selectedFeeRateSatsPerVByte = 5 }),
            ("coins", { $0.wallet.selectedUtxos = [OnchainUtxo(
                outpoint: OnchainOutpoint(txid: String(repeating: "a", count: 64), vout: 0), valueSats: 50000
            )] }),
            ("recipient", { $0.app.scannedOnchainInvoice = OnChainInvoice(
                address: "bcrt1qother", amountSatoshis: 0, label: nil, message: nil, params: nil
            ) }),
            ("source", { $0.app.selectedWalletToPayFrom = .lightning }),
            ("USDT", { $0.app.paykitUsesUsdt = true }),
            ("quote", { $0.app.paykitPaymentTerms = PaykitRequestPricing.Payment(
                amount: PaykitAmount(asset: .btc, atomic: 6007), quoteId: "another", validFrom: nil, expiresAt: nil
            ) }),
            ("an open screen", { $0.path = [.feeRate] }),
        ]
        for (name, change) in changes {
            let send = replacedConfirm()
            let wait = Hold()
            var reads = 0
            send.wallet.whileReadingMaximum = {
                reads += 1
                await wait.wait()
            }
            let first = send.open()
            await eventually("\(name): the swipe waits") { reads == 1 }
            close(first)
            send.setup.isPending = true
            let second = send.open()
            defer { close(second) }
            try await Task.sleep(for: .milliseconds(200))
            change(send)
            wait.release()
            await eventually("\(name): the swipe ends") { send.setup.endedRuns == 1 }
            XCTAssertEqual(send.wallet.payments, [], "\(name): nobody swiped the change")
        }
    }

    func testAReplacedConfirmIsHeldWhileTheEarlierSwipePays() async throws {
        let send = replacedConfirm()
        send.setup.isPending = true
        let swipe = try XCTUnwrap(send.app.swipeOwner.begin())
        try swipe.claim()
        let holds = SwipeBackState.confirmSwipeHolds
        let window = send.open()
        defer { close(window) }
        await eventually("its inputs are held") { SwipeBackState.confirmSwipeHolds == holds + 1 }
        swipe.end()
        await eventually("they are free again") { SwipeBackState.confirmSwipeHolds == holds }
    }

    func testAWarningThatGoesWithItsConfirmIsAnsweredNo() async {
        let send = replacedConfirm()
        send.wallet.totalOnchainSats = 7000
        let window = send.open()
        await eventually("the warning shows") { window.rootViewController?.presentedViewController != nil }
        close(window)
        await eventually("the swipe ends") { send.setup.endedRuns == 1 }
        XCTAssertEqual(send.wallet.payments, [])
    }

    /// The leg goes out through Spark, which refuses it here before sending. Each try opens one failure.
    func testAContactsSparkLegIsTriedOnceFromAReplacedConfirm() async {
        let send = replacedConfirm()
        let endpoint = PaykitEndpoint(methodId: PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue, value: invoice.address)
        send.app.paykitRoute = PaykitRouteUi(
            endpoints: [endpoint],
            offersSparkLeg: true,
            serviceLeg: ServiceRouteLeg(
                service: SparkManager.routeService, endpoint: endpoint, delivered: .sats(6007), debit: .sats(6307),
                atomicity: "trusted", validUntilUnix: 0
            )
        )
        send.app.selectedWalletToPayFrom = .lightning
        let settings = SettingsViewModel.shared
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        settings.useBiometrics = false
        let waits = [Hold(), Hold()]
        send.setup.answerPin = {
            await waits[min(send.setup.pinChecks.count, 2) - 1].wait()
            return true
        }
        let first = send.open()
        await eventually("the first swipe is authorized") { send.setup.pinChecks.count == 1 }
        close(first)
        let second = send.open()
        defer { close(second) }
        await eventually("the second swipe is authorized") { send.setup.pinChecks.count == 2 }
        waits[0].release()
        await eventually("the first swipe ends") { send.setup.endedRuns == 1 }
        XCTAssertEqual(send.path.count, 0, "The earlier swipe sends nothing")
        waits[1].release()
        await eventually("both swipes end", timeout: .seconds(20)) { send.setup.endedRuns == 2 }
        XCTAssertEqual(send.path.count, 1, "One try of the leg")
    }

    private func replacedConfirm() -> ReplacedConfirm {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = false
        settings.coinSelectionMethod = .autopilot
        let send = ReplacedConfirm()
        send.sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        send.app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkytest", isInitialSubscriptionPayment: true)
        send.app.scannedOnchainInvoice = invoice
        send.app.selectedWalletToPayFrom = .onchain
        (send.wallet.sendAmountSats, send.wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
        (send.wallet.totalLightningSats, send.wallet.totalOnchainSats) = (1_000_000, 1_000_000)
        send.setup.isPending = false
        send.setup.pays = true
        send.open = { [unowned self, unowned send] in
            // The shown screen can outlive the test's last use of it
            let send = send
            return host(
                app: send.app, wallet: send.wallet, sheets: send.sheets,
                path: Binding(get: { send.path }, set: { send.path = $0 }), setup: send.setup,
                isSubmittingPayment: Binding(get: { send.isSubmitting }, set: { send.isSubmitting = $0 })
            )
        }
        return send
    }

    func testALinkOpenedDuringThePinWaitsForItsOwnSwipe() async throws {
        try await assertALinkWaitsForItsOwnSwipe(isBeingDecodedAtTheSwipe: false)
    }

    /// Nothing is shown to swipe for until the link is decoded.
    func testALinkBeingDecodedAtTheSwipeWaitsForItsOwn() async throws {
        try await assertALinkWaitsForItsOwnSwipe(isBeingDecodedAtTheSwipe: true)
    }

    func testAPaymentThatEndsKeepsTheAmountOfTheLinkOpenedMeanwhile() {
        let (app, wallet) = (AppViewModel(), WalletViewModel())
        let paid = app.sendStateGeneration

        SendConfirmationView.showSentAmount(1500, of: paid, app: app, wallet: wallet)
        XCTAssertEqual(wallet.sendAmountSats, 1500)

        app.resetSendState()
        wallet.sendAmountSats = 7000
        SendConfirmationView.showSentAmount(1500, of: paid, app: app, wallet: wallet)
        XCTAssertEqual(wallet.sendAmountSats, 7000)
    }

    /// The review before the link stays until the link's opens, over the link's address and its own amount.
    func testAReviewThatSlidesOutForALinkTakesNoSwipe() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let (sheets, wallet) = (SheetViewModel(), WalletViewModel())
        let address = "bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk"
        let link = OnChainInvoice(address: address, amountSatoshis: 5000, label: nil, message: nil, params: nil)
        let app = AppViewModel(
            sheetViewModel: sheets,
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: true, spendableOnchainBalanceSats: 1_000_000, totalLightningBalanceSats: 0,
                        hasChannels: false, hasUsableChannels: false
                    )
                },
                canSendLightning: { _ in false },
                decodeInvoice: { _ in .onChain(invoice: link) }
            )
        )
        app.scannedOnchainInvoice = invoice
        wallet.sendAmountSats = 2000
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        func reviewed(by sheet: SheetConfiguration) -> UUID? {
            app.reviewedSendGeneration(ownsSend: sheet.sendState?.ownsSendState(of: app, presentationID: sheet.presentationID) == true)
        }
        let review = try XCTUnwrap(sheets.activeSheetConfiguration)
        XCTAssertEqual(reviewed(by: review), app.sendStateGeneration)

        // The second link opens while the review still slides out for the first.
        for link in 1 ... 2 {
            try await app.handleDeepLinkData("bitcoin:\(address)?amount=0.00005")
            XCTAssertNil(reviewed(by: review), "Link \(link) is decoded, and its review doesn't open yet")
            PaymentNavigationHelper.openPaymentSheet(
                app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()), settings: .shared, sheetViewModel: sheets
            )
            XCTAssertEqual(app.scannedOnchainInvoice?.address, address)
            XCTAssertEqual(wallet.sendAmountSats, 2000)
            XCTAssertNil(reviewed(by: review), "It would pay the address of link \(link) with the 2,000 sats of the review before")
        }

        await eventually("the link's review opens") { sheets.activeSheetConfiguration != nil }
        let linkReview = try XCTUnwrap(sheets.activeSheetConfiguration)
        XCTAssertEqual(reviewed(by: linkReview), app.sendStateGeneration)
    }

    /// The first payment of a subscription only stands in for the swipe, which a test can't make.
    func testALinkOpenedWhileASwipeIsCheckedShowsNoEarlierSendOrWarningOfItsOwn() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = false
        settings.coinSelectionMethod = .autopilot
        let link = LightningInvoice(
            bolt11: "lnbcrt-link", paymentHash: Data(repeating: 9, count: 32), amountSatoshis: 7000, timestampSeconds: 0, expirySeconds: 0,
            isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
        )
        // Named with the module, as these tests compile their own copy of the service, which the screen doesn't use.
        let activity = Bitkit.CoreService.shared.activity
        let id = link.paymentHash.hex
        try await activity.insert(.lightning(LightningActivity(
            walletId: WalletScope.default, id: id, txType: .sent, status: .succeeded, value: 7000, fee: nil, invoice: link.bolt11,
            message: "", timestamp: 1, preimage: nil, contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
        )))
        addTeardownBlock { _ = try await activity.delete(id: id) }

        for isHardware in [false, true] {
            let name = isHardware ? "while the hardware wallet's earlier send is read" : "while the mining fee is read"
            let (app, wallet, sheets) = (AppViewModel(), ControlledSendWallet(operation: .fee), SheetViewModel())
            let setup = SendConfirmationTestSetup()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkytest", isInitialSubscriptionPayment: true)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
            // The link asks for more than half of the Spending balance, which warns.
            (wallet.totalLightningSats, wallet.totalOnchainSats) = (10000, 1_000_000)
            let generation = app.sendStateGeneration
            let opensLink: @MainActor @Sendable () -> Void = {
                guard app.sendStateGeneration == generation else { return }
                app.resetSendState()
                app.scannedLightningInvoice = link
                app.selectedWalletToPayFrom = .lightning
                wallet.sendAmountSats = link.amountSatoshis
            }
            let hwSend = HwSendCoordinator(retainedSends: HwRetainedSendService(store: AnsweringRetainedSends(whileLoading: opensLink)))
            setup.ownsSend = {
                wallet.whileCalculatingFee = {
                    if isHardware {
                        hwSend.selectWallet("hw1", initialAvailableSats: 1_000_000)
                    } else {
                        opensLink()
                    }
                }
                return app.sendStateGeneration == generation
            }
            setup.isPending = false
            var path: [SendRoute] = []
            let window = host(
                app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup, hwSend: hwSend
            )
            defer { close(window) }

            await eventually("\(name): the swipe is reset") { setup.endedRuns == 1 }
            XCTAssertNil(app.contactPaymentContext, "\(name): the link took Send over")
            XCTAssertEqual(path, [], name)
            XCTAssertNil(window.rootViewController?.presentedViewController, name)
            XCTAssertEqual(wallet.payments, [], name)
        }
    }

    /// The wallet named the lowest rate before the swipe, so the swipe only leads to it.
    func testASwipeWithAFeeThatIsTooLowOpensTheCustomFeeAndTouchesNothing() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in
            settings.pinEnabled = pinEnabled
            SwipeButton.onAppearForTests = nil
            ToastWindowManager.shared.hideToast()
        }
        (settings.pinEnabled, settings.requirePinForPayments, settings.useBiometrics) = (true, true, false)
        settings.coinSelectionMethod = .autopilot
        var swipe: (() async throws -> Void)?
        SwipeButton.onAppearForTests = { swipe = $0 }
        var journalWrites = 0
        let journal = Bitkit.OnchainSendAttemptStore.walletBackupDataChangedPublisher.sink { journalWrites += 1 }
        defer { journal.cancel() }

        let (app, wallet, sheets) = (AppViewModel(), ControlledSendWallet(operation: .fee), SheetViewModel())
        let setup = SendConfirmationTestSetup()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .onchain
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
        (wallet.totalOnchainSats, wallet.spendableOnchainBalanceSats) = (1_000_000, 1_000_000)
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: 10000)
        (wallet.coins, wallet.selectedUtxos) = ([coin], [coin])
        wallet.feeError = Bitkit.OnchainError(.replacementFeeTooLow(minSatsPerVByte: 13, minSatPerKwu: 3001))
        setup.isPending = false
        var path: [SendRoute] = []
        let window = host(app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup)
        defer { close(window) }
        await eventually("the wallet names the rate") { wallet.namedFeeRate == 13 && swipe != nil }

        do {
            try await XCTUnwrap(swipe)()
            XCTFail("The knob must go back")
        } catch is CancellationError {}
        XCTAssertEqual(path, [.feeCustom])
        XCTAssertEqual(setup.pinChecks, [], "Nothing is approved")
        XCTAssertEqual(wallet.payments, [], "Nothing is handed to the send, which alone prepares and holds a transaction")
        XCTAssertEqual(journalWrites, 0)

        // The same swipe goes on once the rate works
        path = []
        (wallet.feeError, wallet.feeUtxos) = (nil, nil)
        wallet.selectedFeeRateSatsPerVByte = 13
        await eventually("the new rate is priced") { wallet.feeUtxos != nil }
        try await Task.sleep(for: .milliseconds(300))
        (setup.pays, setup.answerPin) = (true, { true })
        try? await XCTUnwrap(swipe)()
        XCTAssertEqual(path, [])
        XCTAssertEqual(setup.pinChecks.count, 1)
        XCTAssertEqual(wallet.payments, ["bcrt1qexample 6007"])
    }

    /// The fee rises while the question about an earlier payment is open. The answer to it is no swipe for that fee.
    func testAnAnswerAboutAnEarlierPaymentApprovesTheFeeOfTheSwipe() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in
            settings.pinEnabled = pinEnabled
            SwipeButton.onAppearForTests = nil
        }
        (settings.pinEnabled, settings.requirePinForPayments, settings.useBiometrics) = (true, true, false)
        settings.coinSelectionMethod = .autopilot
        var swipe: (() async throws -> Void)?
        SwipeButton.onAppearForTests = { swipe = $0 }

        let (app, wallet, sheets) = (AppViewModel(), ControlledSendWallet(operation: .fee), SheetViewModel())
        let setup = SendConfirmationTestSetup()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .onchain
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
        (wallet.totalOnchainSats, wallet.spendableOnchainBalanceSats) = (1_000_000, 1_000_000)
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: 10000)
        (wallet.coins, wallet.selectedUtxos) = ([coin], [coin])
        (setup.isPending, setup.pays, setup.answerPin) = (false, true, { true })

        let alice = String(repeating: "y", count: 52)
        app.contactPaymentContext = ContactPaymentContext(publicKey: alice, incomingPaymentRequest: nil)
        let source = OpenPaymentsSource()
        source.drop(
            String(repeating: "a1", count: 32), coins: [OnchainOutpoint(txid: String(repeating: "c3", count: 32), vout: 0)],
            to: "bcrt1qearlier", contact: alice
        )
        let flow = EarlierPaymentFlow(earlierPayments: OnchainEarlierPayments(
            openPayments: OnchainOpenPayments(environment: source.environment, defaults: MemoryDefaults())
        ))
        let window = host(
            app: app, wallet: wallet, sheets: sheets, path: .constant([]), setup: setup, earlierPayments: flow
        )
        defer { close(window) }
        await eventually("the fee is priced") { wallet.feeUtxos != nil && swipe != nil }
        try await Task.sleep(for: .milliseconds(300))

        let fullSwipe = try XCTUnwrap(swipe)
        let run = Task { try? await fullSwipe() }
        await eventually("the question is open") { flow.alert.prompt != nil }
        (wallet.feeSats, wallet.feeUtxos) = (99, nil)
        wallet.selectedFeeRateSatsPerVByte = 13
        await eventually("the new rate is priced") { wallet.feeUtxos != nil }
        try await Task.sleep(for: .milliseconds(300))
        flow.alert.answer(.payAnyway)
        await run.value
        XCTAssertEqual(wallet.payments, ["bcrt1qexample 6007"])
        XCTAssertEqual(wallet.reviewedFees, [10], "The send stops at a higher fee and asks for a swipe")
    }

    /// Sending the earlier payment again needs no higher fee, so it must not wait for one.
    func testTheQuestionAboutAnEarlierPaymentComesBeforeAFeeThatIsTooLow() async throws {
        for rate in [UInt64(13), 1200] {
            let review = savingsReview(
                afterEarlierPayment: true,
                feeError: Bitkit.OnchainError(.replacementFeeTooLow(minSatsPerVByte: rate, minSatPerKwu: rate * 250))
            )
            defer { close(review.window) }
            await eventually("the wallet names the rate") { review.wallet.namedFeeRate == rate && review.fullSwipe != nil }

            let first = try await review.swipe(answer: .payAnyway)
            XCTAssertFalse(first.goesOn)
            XCTAssertEqual(first.prompts.first?.answers, [.sendAgain, .payAnyway])
            XCTAssertEqual(review.path, rate == 13 ? [.feeCustom] : [], "\(rate) cannot be typed")
            XCTAssertEqual(review.setup.pinChecks, [])
            XCTAssertEqual(review.wallet.payments, [])
            XCTAssertEqual(review.openPayments.list.map(\.isAnotherMade), [false], "nothing is noted before the fee works")

            // A rate that can be chosen is told once with the answer, then the question is back; the other one asks each time
            review.path = []
            let second = try await review.swipe(answer: .cancel)
            XCTAssertEqual(second.prompts.count, rate == 13 ? 0 : 1)
            review.path = []
            let third = try await review.swipe(answer: .cancel)
            XCTAssertEqual(third.prompts.count, 1)
            XCTAssertEqual(review.path, [])
        }
    }

    /// Without the check of the swipe the old amount goes out from fewer coins, or fails without saying why.
    func testASwipeWithAMaximumThatShrankShowsTheNewAmountAndPaysNothing() async throws {
        let review = savingsReview()
        defer { close(review.window) }
        await eventually("the fee is priced") { review.wallet.feeUtxos != nil && review.fullSwipe != nil }
        try await Task.sleep(for: .milliseconds(300))

        review.wallet.maximumNow = 4000
        let first = try await review.swipe()
        XCTAssertFalse(first.goesOn)
        XCTAssertEqual(review.wallet.sendAmountSats, 4000)
        XCTAssertEqual(review.setup.pinChecks, [])
        XCTAssertEqual(review.wallet.payments, [])
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "SendAmountChangedToast")

        review.wallet.maximumNow = nil
        try await Task.sleep(for: .milliseconds(300))
        _ = try await review.swipe()
        XCTAssertEqual(review.setup.pinChecks.count, 1)
        XCTAssertEqual(review.wallet.payments, ["bcrt1qexample 4000"])
    }

    /// A prepared payment never goes out with other coins, or another fee, than the swipe approved.
    func testACoinThatIsGoneAtTheSwipeGetsOthersAndANewSwipe() async throws {
        let refused = Bitkit.OnchainSendAttemptError.preDispatch(Bitkit.OnchainError(.coinsChanged))
        let other = OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "2", count: 64), vout: 0), valueSats: 20000)
        for newFee in [UInt64(700), nil] {
            let review = savingsReview()
            defer { close(review.window) }
            await eventually("the fee is priced") { review.wallet.feeUtxos != nil && review.fullSwipe != nil }
            try await Task.sleep(for: .milliseconds(300))
            (review.wallet.onchainEnd, review.wallet.isCoinGone, review.wallet.coins) = (refused, true, [other])
            let reviewedFee = review.wallet.feeSats
            if let newFee {
                review.wallet.whileSending = { [wallet = review.wallet] in wallet.feeSats = newFee }
            }

            let first = try await review.swipe()
            XCTAssertFalse(first.goesOn)
            XCTAssertEqual(review.wallet.selectedUtxos, [other])
            XCTAssertEqual(review.path, [])
            XCTAssertEqual(review.wallet.payments, ["bcrt1qexample 6007"])
            let toast = ToastWindowManager.shared.currentToast
            XCTAssertEqual(toast?.accessibilityIdentifier, "SendCoinsChangedToast")
            XCTAssertEqual(toast?.title, t(newFee == nil ? "wallet__send_error_tx_failed" : "wallet__send_fee_increased_title"))

            review.wallet.isCoinGone = false
            _ = try await review.swipe()
            XCTAssertEqual(review.setup.pinChecks.count, 2, "approved anew")
            XCTAssertEqual(review.wallet.reviewedFees, [reviewedFee, newFee ?? reviewedFee])
        }
    }

    func testCoinsOfTheUserStayWhenOneIsGone() async throws {
        let review = savingsReview()
        defer { close(review.window) }
        await eventually("the fee is priced") { review.wallet.feeUtxos != nil && review.fullSwipe != nil }
        try await Task.sleep(for: .milliseconds(300))
        SettingsViewModel.shared.coinSelectionMethod = .manual
        let picked = review.wallet.selectedUtxos
        review.wallet.onchainEnd = Bitkit.OnchainSendAttemptError.preDispatch(Bitkit.OnchainError(.coinsSpent))
        (review.wallet.isCoinGone, review.wallet.coins) = (true, [])

        let listRead = Task { [wallet = review.wallet] in
            await eventually("the coins are read again") { wallet.preparationCount == 1 }
            wallet.resume()
        }
        let first = try await review.swipe()
        await listRead.value
        XCTAssertFalse(first.goesOn)
        XCTAssertEqual(review.wallet.selectedUtxos, picked)
        XCTAssertEqual(review.path, [])
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "SendCoinGoneToast")
    }

    /// Without other coins the payment cannot be made, and a payment that expired has lost none.
    func testARefusalWithoutOtherCoinsSaysSoAndOneWithAllCoinsStaysAFailure() async throws {
        for isGone in [true, false] {
            let review = savingsReview()
            defer { close(review.window) }
            await eventually("the fee is priced") { review.wallet.feeUtxos != nil && review.fullSwipe != nil }
            try await Task.sleep(for: .milliseconds(300))
            review.wallet.onchainEnd = Bitkit.OnchainSendAttemptError.preDispatch(Bitkit.OnchainError(.coinsChanged))
            review.wallet.isCoinGone = isGone
            review.wallet.coinsAtRate = { _ in throw Bitkit.OnchainError(.insufficientFunds) }

            _ = try await review.swipe()
            XCTAssertEqual(review.path.isEmpty, isGone)
            if isGone {
                XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "InsufficientSavingsToast")
            }
        }
    }

    func testOnlyAPaymentThatWasNotSentCanLackACoin() {
        let cases: [(Error, Bool)] = [
            (Bitkit.OnchainSendAttemptError.preDispatch(Bitkit.OnchainError(.coinsSpent)), true),
            (Bitkit.OnchainSendAttemptError.preDispatch(Bitkit.OnchainError(.coinsChanged)), true),
            (Bitkit.OnchainSendAttemptError.preDispatch(Bitkit.OnchainError(.insufficientFunds)), false),
            (Bitkit.OnchainError(.coinsSpent), false),
            (Bitkit.OnchainSendAttemptError.unresolved, false),
        ]
        for (error, mayLack) in cases {
            XCTAssertEqual(SendConfirmationView.mayLackACoin(error), mayLack, "\(error)")
        }
    }

    /// A request is for its amount and nothing less.
    func testASwipeForARequestWithAMaximumThatShrankGoesBackToTheAmount() async throws {
        let request = try onchainRequest(isQuoted: false)
        let review = savingsReview(request: request)
        defer { close(review.window) }
        await eventually("the fee is priced") { review.wallet.feeUtxos != nil && review.fullSwipe != nil }
        try await Task.sleep(for: .milliseconds(300))
        let amount = review.wallet.sendAmountSats

        review.wallet.maximumNow = 4000
        _ = try await review.swipe()
        XCTAssertEqual(review.path, [.amount])
        XCTAssertEqual(review.wallet.sendAmountSats, amount)
        XCTAssertEqual(review.setup.pinChecks, [])
        XCTAssertEqual(review.wallet.payments, [])
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "InsufficientSavingsToast")
    }

    /// The note says that another payment was made. One that may be out keeps it.
    func testASendThatEndsBeforeTheHandOverTakesBackTheNoteOfAnotherPayment() async throws {
        let ends: [(Error, Bool)] = [
            (Bitkit.OnchainSendAttemptError.preDispatch(Bitkit.OnchainError(.feeRateTooLow(minSatsPerVByte: 13, minSatPerKwu: 3001))), false),
            (CancellationError(), false),
            (Bitkit.OnchainSendAttemptError.unresolved, true),
        ]
        for (end, staysNoted) in ends {
            let review = savingsReview(afterEarlierPayment: true)
            defer { close(review.window) }
            await eventually("the fee is priced") { review.wallet.feeUtxos != nil && review.fullSwipe != nil }
            try await Task.sleep(for: .milliseconds(300))
            review.wallet.onchainEnd = end
            var notedAtTheSend: [Bool] = []
            review.wallet.whileSending = { notedAtTheSend = review.openPayments.list.map(\.isAnotherMade) }

            _ = try await review.swipe(answer: .payAnyway)
            XCTAssertEqual(notedAtTheSend, [true])
            XCTAssertEqual(review.openPayments.list.map(\.isAnotherMade), [staysNoted], "\(end)")
        }
    }

    /// The question that stays open would hold the swipe of the payment that took its place.
    func testAQuestionEndsWhenALinkTakesTheReviewOver() async throws {
        let review = savingsReview(afterEarlierPayment: true)
        defer { close(review.window) }
        await eventually("the fee is priced") { review.wallet.feeUtxos != nil && review.fullSwipe != nil }
        try await Task.sleep(for: .milliseconds(300))
        let fullSwipe = try XCTUnwrap(review.fullSwipe)
        let run = Task { try? await fullSwipe() }
        await eventually("the question is open") { review.flow.alert.prompt != nil }
        review.app.resetSendState()
        await eventually("the question is closed") { review.flow.alert.prompt == nil }
        await run.value
        XCTAssertEqual(review.wallet.payments, [])
    }

    /// The review of a payment from Savings with a PIN, and what a test drives it with.
    @MainActor
    private final class SavingsReview {
        let (app, wallet, sheets) = (AppViewModel(), ControlledSendWallet(operation: .fee), SheetViewModel())
        let setup = SendConfirmationTestSetup()
        let source = OpenPaymentsSource()
        lazy var openPayments = OnchainOpenPayments(environment: source.environment, defaults: MemoryDefaults())
        lazy var flow = EarlierPaymentFlow(earlierPayments: OnchainEarlierPayments(openPayments: openPayments))
        var path: [SendRoute] = []
        var fullSwipe: (() async throws -> Void)?
        var window: UIWindow!

        /// Runs a full swipe and gives `answer` to each question.
        func swipe(answer: EarlierPaymentAlert.Answer = .cancel) async throws -> (goesOn: Bool, prompts: [EarlierPaymentAlert.Prompt]) {
            var prompts: [EarlierPaymentAlert.Prompt] = []
            let asked = flow.alert.$prompt.compactMap { $0 }.sink { [flow] prompt in
                prompts.append(prompt)
                Task { @MainActor in flow.alert.answer(answer) }
            }
            defer { asked.cancel() }
            do {
                try await XCTUnwrap(fullSwipe)()
                return (true, prompts)
            } catch is CancellationError {
                return (false, prompts)
            }
        }
    }

    /// The review prices the fee as soon as it is shown, so `feeError` is set before.
    private func savingsReview(
        request: PaykitPaymentRequest? = nil, afterEarlierPayment: Bool = false, feeError: Error? = nil
    ) -> SavingsReview {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in
            settings.pinEnabled = pinEnabled
            SwipeButton.onAppearForTests = nil
            ToastWindowManager.shared.hideToast()
        }
        (settings.pinEnabled, settings.requirePinForPayments, settings.useBiometrics) = (true, true, false)
        settings.coinSelectionMethod = .autopilot

        let review = SavingsReview()
        SwipeButton.onAppearForTests = { [weak review] in review?.fullSwipe = $0 }
        let (app, wallet) = (review.app, review.wallet)
        wallet.feeError = feeError
        review.sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .onchain
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
        (wallet.totalOnchainSats, wallet.spendableOnchainBalanceSats) = (1_000_000, 1_000_000)
        let coin = OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: 10000)
        (wallet.coins, wallet.selectedUtxos) = ([coin], [coin])
        (review.setup.isPending, review.setup.pays, review.setup.answerPin) = (false, true, { true })
        if let request {
            app.contactPaymentContext = ContactPaymentContext(publicKey: request.counterparty, incomingPaymentRequest: request)
            app.paykitPaymentTerms = try? request.payment(using: app.paykitPaymentMethod)
            app.paykitReviewedAmount = app.paykitPaymentTerms?.amount
            wallet.sendAmountSats = app.paykitReviewedAmount?.atomic
        }
        if afterEarlierPayment {
            let alice = String(repeating: "y", count: 52)
            app.contactPaymentContext = ContactPaymentContext(publicKey: alice, incomingPaymentRequest: nil)
            review.source.drop(
                String(repeating: "a1", count: 32), coins: [OnchainOutpoint(txid: String(repeating: "c3", count: 32), vout: 0)],
                to: "bcrt1qearlier", contact: alice
            )
        }
        review.window = host(
            app: app, wallet: wallet, sheets: review.sheets, path: Binding(get: { review.path }, set: { review.path = $0 }),
            setup: review.setup, earlierPayments: review.flow
        )
        return review
    }

    func testARefusedPaymentLeavesNoContactForItsInvoice() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = false
        settings.coinSelectionMethod = .autopilot
        let suite = "SendConfirmationLifecycleTests.\(UUID().uuidString)"
        // Named with the module, as these tests compile their own copy of the service, which the screen doesn't use.
        let (contacts, defaults) = try (Bitkit.ActivityService.sentPaymentContacts, XCTUnwrap(UserDefaults(suiteName: suite)))
        Bitkit.ActivityService.sentPaymentContacts = Bitkit.SentPaymentContacts(defaults: defaults)
        addTeardownBlock {
            Bitkit.ActivityService.sentPaymentContacts = contacts
            defaults.removePersistentDomain(forName: suite)
        }
        let hash = Data(repeating: 9, count: 32)
        // Without a node the payment is refused before it goes out. One that went out and is still pending keeps its contact.
        let cases: [(refusal: Error?, contact: String?)] = [(Bitkit.AppError(serviceError: .nodeNotSetup), nil), (nil, "pubkytest")]
        for (refusal, contact) in cases {
            let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel())
            let (wallet, sheets, setup) = (ControlledSendWallet(operation: .fee), SheetViewModel(), SendConfirmationTestSetup())
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedLightningInvoice = LightningInvoice(
                bolt11: "test-invoice", paymentHash: hash, amountSatoshis: 6007, timestampSeconds: 0, expirySeconds: 0,
                isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
            )
            app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkytest", isInitialSubscriptionPayment: true)
            app.selectedWalletToPayFrom = .lightning
            (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
            (wallet.totalLightningSats, wallet.totalOnchainSats) = (1_000_000, 1_000_000)
            (wallet.lightningRefusal, wallet.lightningEnd) = (refusal, Bitkit.PaymentTimeoutError.timedOut)
            (setup.isPending, setup.pays) = (false, true)
            var path: [SendRoute] = []
            let window = host(app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup)
            defer { close(window) }

            await eventually("the payment ends") { setup.endedRuns == 1 }
            XCTAssertEqual(wallet.lightningRequests, 1)
            XCTAssertEqual(wallet.payments, refusal == nil ? ["test-invoice 6007"] : [])
            XCTAssertEqual(Bitkit.ActivityService.sentPaymentContacts.contact(forPaymentHash: hash.hex), contact)
        }
    }

    private func assertALinkWaitsForItsOwnSwipe(isBeingDecodedAtTheSwipe: Bool) async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in settings.pinEnabled = pinEnabled }
        settings.pinEnabled = true
        settings.requirePinForPayments = true
        settings.useBiometrics = false
        settings.coinSelectionMethod = .autopilot
        func lightning(_ bolt11: String, sats: UInt64) -> LightningInvoice {
            LightningInvoice(
                bolt11: bolt11, paymentHash: Data(repeating: 9, count: 32), amountSatoshis: sats, timestampSeconds: 0, expirySeconds: 0,
                isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
            )
        }
        // An invoice without an amount would go out with the amount of the send before, and so would the address.
        let links: [(link: String, payment: BitkitCore.Scanner)] = [
            ("lnbcrt-link", .lightning(invoice: lightning("lnbcrt-link", sats: 0))),
            ("bitcoin:link", .onChain(invoice: OnChainInvoice(
                address: "bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk", amountSatoshis: 7000, label: nil, message: nil, params: nil
            ))),
        ]
        for (link, payment) in links {
            var isDecoded = !isBeingDecodedAtTheSwipe
            let app = AppViewModel(
                sheetViewModel: SheetViewModel(),
                navigationViewModel: NavigationViewModel(),
                scanPaymentOperations: ScanPaymentOperations(
                    state: {
                        ScanPaymentState(
                            isNodeRunning: true, spendableOnchainBalanceSats: 1_000_000, totalLightningBalanceSats: 1_000_000,
                            hasChannels: true, hasUsableChannels: true
                        )
                    },
                    canSendLightning: { _ in true },
                    decodeInvoice: { _ in
                        while !isDecoded {
                            await Task.yield()
                        }
                        return payment
                    }
                )
            )
            let (wallet, sheets, setup) = (ControlledSendWallet(operation: .fee), SheetViewModel(), SendConfirmationTestSetup())
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            var opened: Task<Void, Error>?
            let generation = app.sendStateGeneration
            setup.ownsSend = { app.sendStateGeneration == generation }
            if isBeingDecodedAtTheSwipe {
                opened = Task { try await app.handleDeepLinkData(link) }
                await eventually("the link takes Send over") { app.sendStateGeneration != generation }
            } else {
                app.scannedLightningInvoice = lightning("test-invoice", sats: 6007)
            }
            // It goes out without a swipe, by the same steps as after one.
            app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkytest", isInitialSubscriptionPayment: true)
            app.selectedWalletToPayFrom = .lightning
            (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (6007, 2)
            (wallet.totalLightningSats, wallet.totalOnchainSats) = (1_000_000, 1_000_000)
            setup.isPending = false
            setup.answerPin = {
                isDecoded = true
                do {
                    try await (opened ?? Task { try await app.handleDeepLinkData(link) }).value
                } catch {
                    XCTFail("\(link): \(error)")
                }
                return true
            }
            var path: [SendRoute] = []
            let window = host(app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup)
            defer { close(window) }

            await eventually("the payment ends") { setup.endedRuns == 1 }

            isDecoded = true
            try await opened?.value
            XCTAssertEqual(setup.pinChecks.count, isBeingDecodedAtTheSwipe ? 0 : 1, link)
            XCTAssertEqual(wallet.payments, [], "Only a swipe on the link's own review pays it")
            XCTAssertEqual(path, [], "The link's review opens, not a failure")
            let shownLink = app.scannedLightningInvoice?.bolt11 ?? app.scannedOnchainInvoice.map { _ in "bitcoin:link" }
            XCTAssertEqual(shownLink, link, "It is still there to review")
        }
    }

    private func host(
        app: AppViewModel,
        wallet: WalletViewModel,
        sheets: SheetViewModel,
        path: Binding<[SendRoute]>,
        navigation: SendConfirmationTestNavigation? = nil,
        setup: SendConfirmationTestSetup? = nil,
        confirmationIsRoot: Bool = false,
        includesAmountScreen: Bool = false,
        isSubmittingPayment: Binding<Bool> = .constant(false),
        hwSend: HwSendCoordinator? = nil,
        earlierPayments: EarlierPaymentFlow? = nil
    ) -> UIWindow {
        let hwSend = hwSend ?? HwSendCoordinator(retainedSends: .inMemory())
        if confirmationIsRoot {
            navigation?.flow.rootRoute = .confirm
        }
        let makeConfirmation = { (isSetupPending: Bool) in
            SendConfirmationView(
                navigationPath: path,
                isSubmittingPayment: isSubmittingPayment,
                hwSend: hwSend,
                requestPinCheck: {
                    guard let setup else {
                        XCTFail("Preparing confirmation must not authorize a payment")
                        return false
                    }
                    setup.pinChecks.append(Task.isCancelled)
                    return await setup.answerPin()
                },
                prepareIncomingPaymentRequest: {
                    if setup?.pays != true {
                        XCTFail("Preparing confirmation must not submit a payment request")
                    }
                },
                routingCacheResetAttempted: false,
                isAmountReviewRequired: Binding(
                    get: { navigation?.flow.isAmountReviewRequired ?? false },
                    set: { navigation?.flow.isAmountReviewRequired = $0 }
                ),
                amountIsRoot: navigation?.flow.rootOverride == .amount,
                isSetupPending: isSetupPending,
                onRunChange: { isRunning in
                    if !isRunning {
                        setup?.endedRuns += 1
                    }
                },
                ownsSend: { setup?.ownsSend() != false },
                earlierPayments: earlierPayments ?? EarlierPaymentFlow()
            )
        }
        let confirmation = SetupObservingConfirmation(setup: setup, makeConfirmation: makeConfirmation)
        let view = Group {
            if let navigation {
                SendConfirmationNavigationHost {
                    @Bindable var navigation = navigation
                    NavigationStack(path: $navigation.path) {
                        Group {
                            if navigation.flow.rootOverride == .amount {
                                SendAmountView(navigationPath: navigation.flow.amountNavigationPath, hwSend: hwSend)
                                    .onAppear { navigation.visibleRoutes.insert(.amount) }
                                    .onDisappear { navigation.visibleRoutes.remove(.amount) }
                            } else if confirmationIsRoot {
                                confirmation
                                    .onAppear { navigation.visibleRoutes.insert(.confirm) }
                                    .onDisappear { navigation.visibleRoutes.remove(.confirm) }
                            } else {
                                Color.clear
                            }
                        }
                        .navigationDestination(for: SendRoute.self) { route in
                            Group {
                                switch route {
                                case .confirm: confirmation
                                case .amount:
                                    if includesAmountScreen {
                                        SendAmountView(navigationPath: navigation.flow.amountNavigationPath, hwSend: hwSend)
                                    } else {
                                        Color.clear
                                    }
                                case .feeRate: SendFeeRate(navigationPath: $navigation.path, hwSend: hwSend)
                                case .feeCustom: SendFeeCustom(navigationPath: $navigation.path, hwSend: hwSend)
                                case .tag: SendTagScreen(navigationPath: $navigation.path)
                                case .utxoSelection: SendUtxoSelectionView(navigationPath: $navigation.path)
                                default: Color.clear
                                }
                            }
                            .onAppear { navigation.visibleRoutes.insert(route) }
                            .onDisappear {
                                navigation.visibleRoutes.remove(route)
                                if route == .confirm {
                                    navigation.confirmationDisappearances += 1
                                }
                            }
                            .id(route)
                        }
                    }
                    .id(navigation.flow.rootRouteGeneration)
                    .transaction { transaction in
                        // Avoid an automatic push racing an animated pop in this test host.
                        transaction.disablesAnimations = true
                    }
                }
            } else {
                confirmation
            }
        }
        .environment(PaykitPaymentRequestManager())
        .environment(HwWalletManager())
        .environment(UsdtWalletManager())
        .environmentObject(app)
        .environmentObject(wallet)
        .environmentObject(sheets)
        .environmentObject(ActivityListViewModel())
        .environmentObject(ContactsManager())
        .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        .environmentObject(FeeEstimatesManager())
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(TagManager())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        if navigation != nil {
            // Navigation transitions need a scene-backed window.
            window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        }
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    private func onchainRequest(
        isQuoted: Bool = true,
        acceptsLightning: Bool = false,
        rates: [ConversionRate] = [
            ConversionRate(asset: "btc", value: "0.00001"),
            ConversionRate(asset: "btc-lightning", value: "0.00002"),
        ],
        deadline: Paykit.PaymentDeadline? = nil
    ) throws -> PaykitPaymentRequest {
        let record = try PaymentRequestRecord(
            counterparty: "pubkycontact",
            paymentRequestId: "550e8400-e29b-41d4-a716-446655440000",
            localRole: .payer,
            state: .proposed,
            proposalStreamItemId: 1,
            proposalOutboundMessageId: nil,
            proposalOutboundStatus: nil,
            proposalEventId: "650e8400-e29b-41d4-a716-446655440000",
            proposalAppId: "bitkit",
            proposalRecordedAt: nil,
            payerAppId: nil,
            executionClaimAppId: nil,
            terms: PaymentRequestTerms(
                amount: PaymentRequestAmount(value: isQuoted ? "2.50" : "0.000025", asset: isQuoted ? "usd" : "btc"),
                paymentReference: PaymentReference(text: "invoice-123"),
                proposalExpiresAt: nil,
                recurrence: nil,
                acceptedPaymentEndpointIdentifiers: acceptsLightning ? [
                    PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue,
                    PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue,
                ] : [PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue],
                paymentEndpoints: nil,
                requiredAppId: "bitkit",
                conversion: isQuoted ? .fixed(rates: rates) : nil,
                paymentDeadline: deadline,
                metadata: PrivateJsonObject(text: "{}")
            ),
            acceptedEventId: nil,
            acceptedOutboundStatus: nil,
            acceptanceRecordedAt: nil,
            rejectedEventId: nil,
            rejectedOutboundStatus: nil,
            canceledEventId: nil,
            canceledOutboundStatus: nil,
            conversionQuotes: [],
            paymentProofs: [],
            lastStreamItemId: 1,
            lastOutboundMessageId: nil,
            lastOutboundStatus: nil,
            lastEventAt: "2027-01-15T08:00:00Z",
            invalidReason: nil
        )
        return try XCTUnwrap(PaykitPaymentRequest(record: record, now: Date(timeIntervalSince1970: 0)))
    }

    private var invoice: OnChainInvoice {
        OnChainInvoice(address: "bcrt1qexample", amountSatoshis: 6007, label: nil, message: nil, params: nil)
    }
}

@Observable
@MainActor
private final class SendConfirmationTestSetup {
    var isPending = true
    /// Whether the payment task was cancelled at each PIN request.
    var pinChecks: [Bool] = []
    var answerPin: () async -> Bool = { false }
    var ownsSend: () -> Bool = { true }
    @ObservationIgnored var endedRuns = 0
    /// Whether the test pays, rather than only prepares the review.
    @ObservationIgnored var pays = false
}

private struct SendConfirmationNavigationHost<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        // Root replacement must be read inside SwiftUI observation, as it is in SendSheet.
        content()
    }
}

private struct SetupObservingConfirmation: View {
    let setup: SendConfirmationTestSetup?
    let makeConfirmation: (Bool) -> SendConfirmationView

    var body: some View {
        makeConfirmation(setup?.isPending ?? false)
    }
}

@Observable
@MainActor
private final class SendConfirmationTestNavigation {
    let flow = SendPresentationState(initialRoute: .options)
    var path: [SendRoute] {
        get { flow.navigationPath }
        set { flow.navigationPath = newValue }
    }

    init() {
        flow.navigationPath = [.confirm]
    }

    var visibleRoutes: Set<SendRoute> = []
    var confirmationDisappearances = 0

    func waitForAppearance(_ route: SendRoute, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while visibleRoutes != [route], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let observedRoutes = visibleRoutes
        XCTAssertEqual(observedRoutes, [route], file: file, line: line)
        guard observedRoutes != [route] else { return }

        XCTContext.runActivity(named: "Navigation appearance deadline") { activity in
            let state = XCTAttachment(string: "expected=\(route) visible=\(observedRoutes) path=\(path)")
            state.name = "navigation-state"
            state.lifetime = .keepAlways
            activity.add(state)

            func describe(_ view: UIView, depth: Int = 0) -> String {
                let row = "\(String(repeating: " ", count: depth))\(type(of: view)) frame=\(view.frame) hidden=\(view.isHidden) firstResponder=\(view.isFirstResponder)\n"
                return row + view.subviews.map { describe($0, depth: depth + 1) }.joined()
            }
            func describe(_ controller: UIViewController, depth: Int = 0) -> String {
                let row = "\(String(repeating: " ", count: depth))\(type(of: controller)) appearing=\(controller.isBeingPresented) disappearing=\(controller.isBeingDismissed) transitioning=\(controller.transitionCoordinator != nil)\n"
                let children = controller.children.map { describe($0, depth: depth + 1) }.joined()
                let presented = controller.presentedViewController.map { describe($0, depth: depth + 1) } ?? ""
                return row + children + presented
            }
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            for (index, window) in windows.enumerated() {
                let controllers = window.rootViewController.map { describe($0) } ?? "No root view controller\n"
                let hierarchy = XCTAttachment(string: "key=\(window.isKeyWindow)\n" + controllers + describe(window))
                hierarchy.name = "deadline-window-\(index)-hierarchy"
                hierarchy.lifetime = .keepAlways
                activity.add(hierarchy)
                guard !window.isHidden, !window.bounds.isEmpty else { continue }
                let screenshot = XCTAttachment(image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
                })
                screenshot.name = "deadline-window-\(index)"
                screenshot.lifetime = .keepAlways
                activity.add(screenshot)
            }
        }
    }
}

/// Holds no earlier send of a hardware wallet, and runs `whileLoading` each time one is looked for.
private struct AnsweringRetainedSends: HwRetainedSendStoring {
    let whileLoading: @MainActor @Sendable () -> Void

    func load(walletId _: String) throws -> HwRetainedSend? {
        DispatchQueue.main.sync { MainActor.assumeIsolated { whileLoading() } }
        return nil
    }

    func save(_: HwRetainedSend) throws {}
    func delete(walletId _: String) throws {}
}

/// What outlives a Confirm that the app lock replaces.
@MainActor
private final class ReplacedConfirm {
    let app = AppViewModel()
    let wallet = ControlledSendWallet(operation: .fee)
    let sheets = SheetViewModel()
    let setup = SendConfirmationTestSetup()
    var path: [SendRoute] = []
    var isSubmitting = false
    var open: () -> UIWindow = { UIWindow() }
}

@MainActor
private final class ControlledSendWallet: WalletViewModel {
    enum Operation { case fee, manualUtxos, selection }

    let started = XCTestExpectation(description: "Send preparation suspended")
    let finished = XCTestExpectation(description: "Send preparation resumed")
    let resumedStarted = XCTestExpectation(description: "Resumed send preparation suspended")
    let coinPrepared = XCTestExpectation(description: "Current send coin preparation applied")
    private let operation: Operation
    private let fails: Bool
    var failsFeeCalculation: Bool
    var feeError: Error?
    var feeSats: UInt64 = 10
    var reviewedFees: [UInt64?] = []
    var coins: [OnchainUtxo] = []
    /// The coins a payment needs at a rate, picked as the app picks them.
    var coinsAtRate: ((UInt32) throws -> [OnchainUtxo])?
    private let suspendsResumedPreparation: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var wasCancelled = false
    private(set) var preparationCount = 0
    private(set) var successfulCoinPreparations = 0
    private(set) var selectedAlgorithm: OnchainCoinSelection?
    var feeUtxos: [OnchainUtxo]?
    private(set) var routingAmounts: [UInt64?] = []
    /// The invoices and addresses paid, each with the amount it was paid with.
    private(set) var payments: [String] = []
    private(set) var lightningRequests = 0
    /// Refuses a Lightning payment before its last check, so nothing goes out.
    var lightningRefusal: Error?
    var whileCalculatingFee: () -> Void = {}
    /// How a Lightning payment that went out ends.
    var lightningEnd: Error = CancellationError()
    /// How a payment from Savings ends.
    var onchainEnd: Error = CancellationError()
    var whileSending: () -> Void = {}
    /// What Savings can send now, when that is less than the maximum under review.
    var maximumNow: UInt64?
    var whileReadingMaximum: () async -> Void = {}
    /// A payment from Savings is on its way until this ends.
    var untilSent: () async -> Void = {}

    init(operation: Operation, fails: Bool = false, failsFeeCalculation: Bool = false, suspendsResumedPreparation: Bool = false) {
        self.operation = operation
        self.fails = fails
        self.failsFeeCalculation = failsFeeCalculation
        self.suspendsResumedPreparation = suspendsResumedPreparation
        super.init(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager()
        )
        // These lifecycles run after the first on-chain sync; before it, Confirm defers a Savings fee failure to the sync
        hasSyncedOnchainSinceStart = true
    }

    override func setFeeRate(speed: TransactionSpeed, isCurrentSend: () -> Bool = { true }) async throws {
        if operation == .fee {
            try await suspend()
        }
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        selectedFeeRateSatsPerVByte = 2
    }

    override func loadAvailableUtxos(isCurrentSend: () -> Bool = { true }) async throws {
        try await suspend()
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        successfulCoinPreparations += 1
        availableUtxos = []
        coinPrepared.fulfill()
    }

    override func setUtxoSelection(
        coinSelectionAlgorythm: OnchainCoinSelection,
        payment: OnchainNewPayment = OnchainNewPayment(),
        isCurrentSend: () -> Bool = { true },
        listSpendable: (() async throws -> [OnchainUtxo])? = nil,
        selectForAmount: ((UInt64, UInt32, OnchainCoinSelection) async throws -> [OnchainUtxo])? = nil
    ) async throws {
        selectedAlgorithm = coinSelectionAlgorythm
        if let coinsAtRate {
            return try await super.setUtxoSelection(
                coinSelectionAlgorythm: coinSelectionAlgorythm, payment: payment, isCurrentSend: isCurrentSend,
                selectForAmount: { _, rate, _ in try coinsAtRate(rate) }
            )
        }
        if operation == .selection {
            try await suspend()
        }
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        successfulCoinPreparations += 1
        selectedUtxos = coins
        coinPrepared.fulfill()
    }

    override func calculateMaxSendableAmount(
        address: String, satsPerVByte: UInt32, coins: [OnchainOutpoint]? = nil, isCurrentSend: () -> Bool = { true }
    ) async throws -> UInt64 {
        UInt64(max(0, spendableOnchainBalanceSats - 10))
    }

    override func calculateTotalFee(address: String, amountSats: UInt64, satsPerVByte: UInt32,
                                    utxosToSpend: [OnchainUtxo]? = nil) async throws -> UInt64
    {
        feeUtxos = utxosToSpend
        whileCalculatingFee()
        if let feeError {
            throw feeError
        }
        if failsFeeCalculation {
            throw Bitkit.AppError(message: "Insufficient funds for fee", debugMessage: nil)
        }
        return feeSats
    }

    override func refreshRoutingFeeEstimate(bolt11: String, amountSats: UInt64?) async {
        routingAmounts.append(amountSats)
        routingFeeEstimateSats = 10
    }

    override func sendWithTimeout(
        bolt11: String,
        sats: UInt64? = nil,
        timeoutSeconds: TimeInterval = 10,
        paymentDeadline: PaykitPreciseInstant? = nil,
        recheckBeforeSubmission: @escaping () async throws -> Void = {},
        afterListening: (@MainActor (String) -> Void)? = nil,
        onTimeout: (@MainActor (String) -> Void)? = nil
    ) async throws -> SettledLightningPayment {
        lightningRequests += 1
        if let lightningRefusal {
            throw lightningRefusal
        }
        try await recheckBeforeSubmission()
        payments.append("\(bolt11) \(sendAmountSats ?? 0)")
        throw lightningEnd
    }

    override func send(
        address: String,
        sats: UInt64,
        isMaxAmount: Bool = false,
        requestId: PaykitPaymentRequest.ID? = nil,
        paymentIdentity: String? = nil,
        followupContext: OnchainSendFollowupContext? = nil,
        reviewedMiningFeeSats: UInt64? = nil,
        reapprovedCandidateTxid: String? = nil,
        paymentDeadline: PaykitPreciseInstant? = nil,
        beforeBroadcastAttempt: () async throws -> Void = {},
        onPreDispatchFailure: (Error) async throws -> Void = { _ in },
        approvePrepared: (Bitkit.PreparedOnchainSend) async throws -> Void = { _ in }
    ) async throws -> OnchainSendOutcome {
        payments.append("\(address) \(sats)")
        reviewedFees.append(reviewedMiningFeeSats)
        whileSending()
        await untilSent()
        throw onchainEnd
    }

    var isCoinGone = false

    override func hasLostCoin() async -> Bool {
        isCoinGone
    }

    override func shrunkMaximum(address _: String) async throws -> UInt64? {
        await whileReadingMaximum()
        return maximumNow
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }

    private func suspend() async throws {
        preparationCount += 1
        if preparationCount == 2, suspendsResumedPreparation {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                resumedStarted.fulfill()
            }
            return
        }
        if preparationCount == 1 {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                started.fulfill()
            }
            wasCancelled = Task.isCancelled
            finished.fulfill()
        }
        if fails {
            throw AppError(message: "UTXO selection unavailable", debugMessage: nil)
        }
    }
}
