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
        let request = onchainRequest(onchainSats: 547)
        let app = AppViewModel()
        app.contactPaymentContext = request
        app.scannedOnchainInvoice = invoice
        let onchainTerms = try XCTUnwrap(app.paykitDestination)

        // Spending funds the Spark leg, which still pays the request's on-chain endpoint.
        app.selectedWalletToPayFrom = .lightning

        XCTAssertEqual(app.paykitDestination, onchainTerms)
    }

    func testASparkLegIgnoresTheUnselectedLnurlsPrice() throws {
        snapshotAppDefaultsDomain()
        let request = onchainRequest(onchainSats: 547, lightning: .bolt11(5000))
        let app = AppViewModel()
        app.contactPaymentContext = request
        app.scannedOnchainInvoice = invoice
        let onchainTerms = try XCTUnwrap(app.paykitDestination)
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: invoice.address)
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

        XCTAssertEqual(app.paykitDestination, onchainTerms, "The leg pays the on-chain endpoint")
    }

    func testAChangedServiceAmountOrFeeRequiresAnotherSwipe() throws {
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: invoice.address)
        func route(_ delivered: UInt64, _ debit: UInt64) -> PaykitRouteUi {
            PaykitRouteUi(
                endpoints: [endpoint], offersSparkLeg: true,
                serviceLeg: ServiceRouteLeg(
                    service: SparkManager.routeService, endpoint: endpoint, delivered: .sats(delivered), debit: .sats(debit),
                    atomicity: "trusted", validUntilUnix: 0
                )
            )
        }

        let reviewed = route(5000, 5300)
        try SendConfirmationView.checkServiceTerms(reviewed: reviewed, current: reviewed)
        try SendConfirmationView.checkServiceTerms(reviewed: nil, current: nil)
        XCTAssertThrowsError(try SendConfirmationView.checkServiceTerms(reviewed: nil, current: reviewed))
        for current in [route(5000, 5301), route(5001, 5301), nil] {
            XCTAssertThrowsError(try SendConfirmationView.checkServiceTerms(reviewed: reviewed, current: current)) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
    }

    func testQuotedWalletSwitchRebindsAmountOnConfirmation() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let request = onchainRequest(onchainSats: 547, lightning: .bolt11(5000))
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
        app.contactPaymentContext = request
        app.paykitPaymentTerms = app.paykitDestination
        app.paykitReviewedAmount = app.paykitPaymentTerms?.price
        wallet.sendAmountSats = app.paykitReviewedAmount?.atomic
        wallet.selectedFeeRateSatsPerVByte = 2
        SettingsViewModel.shared.coinSelectionMethod = .autopilot
        var path: [SendRoute] = []
        let window = host(app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }))
        defer { close(window) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.sendAmountSats, 5000)

        app.selectedWalletToPayFrom = .onchain
        try await waitFor(wallet.started)
        XCTAssertTrue(path.isEmpty)
        XCTAssertEqual(wallet.sendAmountSats, 547)
        XCTAssertEqual(app.paykitPaymentTerms, app.paykitDestination)
        XCTAssertEqual(app.paykitReviewedAmount, app.paykitPaymentTerms?.price)
        wallet.resume()
        try await waitFor(wallet.finished)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(path.isEmpty)

        app.selectedWalletToPayFrom = .lightning
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(path.isEmpty)
        XCTAssertEqual(wallet.sendAmountSats, 5000)
        XCTAssertEqual(app.paykitPaymentTerms, app.paykitDestination)
        XCTAssertEqual(app.paykitReviewedAmount, app.paykitPaymentTerms?.price)
        XCTAssertEqual(wallet.routingAmounts.last, 5000)
    }

    func testQuotedWalletSwitchRequiresReviewForUnavailableExpiredOrBelowMinimumTerms() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for failure in ["unreviewed", "unavailable", "lightningMinimum", "onchainMinimum"] {
            let request = onchainRequest(lightning: .lnurl(5000))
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
            app.contactPaymentContext = request
            app.paykitPaymentTerms = app.paykitDestination
            app.paykitReviewedAmount = app.paykitPaymentTerms?.price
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

                let changed = onchainRequest(
                    onchainSats: failure == "onchainMinimum" ? 546 : 2500,
                    lightning: failure == "unavailable" ? nil : .lnurl(failure == "lightningMinimum" ? 250 : 5000)
                )
                app.contactPaymentContext = changed
                app.selectedWalletToPayFrom = failure == "onchainMinimum" ? .onchain : .lightning
            }

            await waitUntil { navigation.path == [.amount] }
            XCTAssertEqual(navigation.path, [.amount], failure)
            XCTAssertNil(app.paykitPaymentTerms, failure)
            XCTAssertNil(app.paykitReviewedAmount, failure)
            if failure == "onchainMinimum" {
                XCTAssertEqual(wallet.preparationCount, 0, failure)
            } else {
                XCTAssertTrue(wallet.routingAmounts.isEmpty, failure)
            }
            _ = try XCTUnwrap(navigation.path.popLast(), failure)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(navigation.path.isEmpty, "Back must not reopen Amount: " + failure)
            XCTAssertNil(sheets.activeSheetConfiguration, "Back must close the fallback review: " + failure)
        }
    }

    func testDirectQuotedOnchainReviewPreparesSavedCoinSelection() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let request = onchainRequest()
        for (manual, fails, retryRate) in [
            (false, false, false), (true, false, false), (false, true, false), (true, true, false), (false, false, true),
        ] {
            let wallet = ControlledSendWallet(operation: manual ? .manualUtxos : .selection, fails: fails)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = request
            app.paykitPaymentTerms = app.paykitDestination
            app.paykitReviewedAmount = app.paykitPaymentTerms?.price
            wallet.sendAmountSats = app.paykitPaymentTerms?.units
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
            try await waitFor(wallet.started)
            wallet.resume()
            try await waitFor(wallet.finished)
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

    func testOnlyARequestFromBeforeARestoreSaysItMayHaveBeenCanceled() async throws {
        snapshotAppDefaultsDomain()
        for isHeld in [true, false] {
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = onchainRequest(isQuoted: false, isHeld: isHeld)
            let wallet = ControlledSendWallet(operation: .selection)
            wallet.sendAmountSats = 2500
            let window = host(
                app: app, wallet: wallet, sheets: sheets, path: .constant([]), navigation: nil, setup: SendConfirmationTestSetup()
            )
            defer { close(window) }
            try await Task.sleep(for: .milliseconds(200))

            let text = try renderedText(window)
            XCTAssertTrue(text.contains("invoice-123"), "Missing the request: \(text)")
            XCTAssertEqual(text.contains("may have been canceled"), isHeld, text)
        }
    }

    func testRequestHardwareFundingWaitsForSetupBeforePreparingCoins() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for (manual, quoted) in [(false, false), (true, false), (false, true), (true, true)] {
            let request = onchainRequest(isQuoted: quoted)
            let wallet = ControlledSendWallet(operation: manual ? .manualUtxos : .selection, fails: !manual)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = request
            app.paykitPaymentTerms = app.paykitDestination
            app.paykitReviewedAmount = app.paykitPaymentTerms?.price
            wallet.sendAmountSats = app.paykitPaymentTerms?.units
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
            XCTAssertEqual(app.paykitReviewedAmount, app.paykitPaymentTerms?.price)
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
            let request = onchainRequest(isQuoted: quoted)
            let wallet = ControlledSendWallet(operation: manual ? .manualUtxos : .selection, fails: true)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = request
            app.paykitPaymentTerms = app.paykitDestination
            app.paykitReviewedAmount = app.paykitPaymentTerms?.price
            wallet.sendAmountSats = app.paykitPaymentTerms?.units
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
            try await waitFor(wallet.started)
            wallet.resume()
            try await waitFor(wallet.finished)
            try await navigation.waitForAppearance(.amount)
            XCTAssertEqual(navigation.path, [.amount])
            XCTAssertNotNil(sheets.activeSheetConfiguration)
            XCTAssertNil(wallet.selectedUtxos)
            XCTAssertNil(app.paykitPaymentTerms)
            XCTAssertNil(app.paykitReviewedAmount)
            let preparationsBeforeBack = wallet.preparationCount

            guard navigation.path.last == .amount else { continue }
            if reviewAgain {
                app.paykitPaymentTerms = app.paykitDestination
                app.paykitReviewedAmount = app.paykitPaymentTerms?.price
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
            let request = onchainRequest(isQuoted: quoted)
            let wallet = ControlledSendWallet(operation: .selection, failsFeeCalculation: true)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            app.contactPaymentContext = request
            app.paykitPaymentTerms = app.paykitDestination
            app.paykitReviewedAmount = app.paykitPaymentTerms?.price
            wallet.sendAmountSats = app.paykitPaymentTerms?.units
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
            try await waitFor(wallet.started)
            wallet.resume()
            try await waitFor(wallet.finished)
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
                app.paykitPaymentTerms = app.paykitDestination
                app.paykitReviewedAmount = app.paykitPaymentTerms?.price
            }
            navigation.path.removeLast()
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(navigation.path.isEmpty)
            XCTAssertNil(sheets.activeSheetConfiguration, "Rebound terms alone must not revive a confirmation whose fee failed")
            XCTAssertEqual(wallet.preparationCount, preparationsBeforeBack)
        }
    }

    func testManualRequestFeeFailureBackClosesConfirmationRoot() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let request = onchainRequest()
        let wallet = ControlledSendWallet(operation: .manualUtxos, failsFeeCalculation: true)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .onchain
        app.contactPaymentContext = request
        app.paykitPaymentTerms = app.paykitDestination
        app.paykitReviewedAmount = app.paykitPaymentTerms?.price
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
        try await waitFor(wallet.started)
        wallet.resume()
        try await waitFor(wallet.finished)
        try await navigation.waitForAppearance(.utxoSelection)
        // The picker permits coins covering the amount before the fee is calculated.
        wallet.selectedUtxos = try [SpendableUtxo(
            outpoint: OutPoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: XCTUnwrap(wallet.sendAmountSats)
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
        let request = onchainRequest(lightning: .bolt11(5000))
        let wallet = ControlledSendWallet(operation: .selection, failsFeeCalculation: true)
        wallet.coins = [SpendableUtxo(outpoint: OutPoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: 10000)]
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
        app.contactPaymentContext = request
        app.paykitPaymentTerms = app.paykitDestination
        app.paykitReviewedAmount = app.paykitPaymentTerms?.price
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
        try await waitFor(wallet.started)
        wallet.resume()
        try await waitFor(wallet.finished)
        try await navigation.waitForAppearance(.amount)
        XCTAssertNil(app.paykitPaymentTerms)
        XCTAssertNil(app.paykitReviewedAmount)

        wallet.failsFeeCalculation = false
        ToastWindowManager.shared.hideToast()
        // Replay the Amount continuation at the same navigation binding used by the real screen.
        app.paykitPaymentTerms = app.paykitDestination
        app.paykitReviewedAmount = app.paykitPaymentTerms?.price
        wallet.sendAmountSats = app.paykitReviewedAmount?.atomic
        try await wallet.setUtxoSelection(coinSelectionAlgorythm: SettingsViewModel.shared.coinSelectionAlgorithm)
        navigation.flow.amountNavigationPath.wrappedValue.append(.confirm)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(app.paykitReviewedAmount, app.paykitDestination?.price)
        XCTAssertEqual(wallet.sendAmountSats, app.paykitReviewedAmount?.atomic)

        app.selectedWalletToPayFrom = .lightning
        try await Task.sleep(for: .milliseconds(300))
        let preparationsBeforeSwitch = wallet.successfulCoinPreparations
        app.selectedWalletToPayFrom = .onchain
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(wallet.successfulCoinPreparations, preparationsBeforeSwitch + 1,
                       "Only the visible confirmation may prepare the switched wallet")
        XCTAssertEqual(app.paykitReviewedAmount, app.paykitDestination?.price)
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
        let request = onchainRequest()
        let wallet = ControlledSendWallet(operation: .manualUtxos)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .onchain
        app.contactPaymentContext = request
        app.paykitPaymentTerms = app.paykitDestination
        app.paykitReviewedAmount = app.paykitPaymentTerms?.price
        wallet.sendAmountSats = app.paykitPaymentTerms?.units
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
        try await waitFor(wallet.started)
        wallet.resume()
        try await waitFor(wallet.finished)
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
        let coins = [SpendableUtxo(outpoint: OutPoint(txid: String(repeating: "1", count: 64), vout: 0), valueSats: 10000)]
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
                try await waitFor(wallet.started)

                app.resetSendState()
                wallet.resetSendState(speed: .normal)
                if replacement {
                    sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
                    app.scannedOnchainInvoice = invoice
                    wallet.sendAmountSats = 6007
                }
                wallet.resume()
                try await waitFor(wallet.finished)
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
        try await waitFor(wallet.started)
        window.rootViewController = UIHostingController(rootView: Color.black)
        try await Task.sleep(for: .milliseconds(100))
        wallet.resume()
        try await waitFor(wallet.finished)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(wallet.wasCancelled)
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
        XCTAssertNil(wallet.selectedUtxos)
    }

    /// A code's address asks for another amount than its invoice, or than was entered for an invoice without one. An invoice
    /// that has expired is gone after the switch, so a failure can't go back to it.
    func testActiveSwitchPreparesUtxosAndStillReportsGenuineErrors() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        for operation in [ControlledSendWallet.Operation.fee, .manualUtxos, .selection] {
            for (fails, isExpired, invoiceSats) in [
                (false, false, 7000), (true, false, 7000), (true, false, 0), (false, true, 7000), (true, true, 7000),
            ] as [(Bool, Bool, UInt64)] {
                let name = "\(operation), fails: \(fails), expired: \(isExpired), invoice: \(invoiceSats)"
                let wallet = ControlledSendWallet(operation: operation, fails: fails)
                let app = AppViewModel()
                let sheets = SheetViewModel()
                sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
                app.scannedOnchainInvoice = invoice
                app.scannedLightningInvoice = LightningInvoice(
                    bolt11: "code-invoice", paymentHash: Data(), amountSatoshis: invoiceSats,
                    timestampSeconds: isExpired ? 0 : UInt64(Date().timeIntervalSince1970), expirySeconds: 3600, isExpired: isExpired,
                    description: nil, networkType: .regtest, payeeNodeId: nil
                )
                app.selectedWalletToPayFrom = .lightning
                wallet.sendAmountSats = 7000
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
                app.payOnchain(from: wallet)
                path = []
                try await waitFor(wallet.started)
                wallet.resume()
                try await waitFor(wallet.finished)
                if fails, isExpired, operation == .fee {
                    await waitUntil { wallet.feeRateLoadFailed }
                    XCTAssertTrue(wallet.feeRateLoadFailed, "The swipe offers to try again")
                }
                try await Task.sleep(for: .milliseconds(100))

                let returns = fails && !isExpired
                XCTAssertEqual(app.selectedWalletToPayFrom, returns ? .lightning : .onchain, name)
                XCTAssertEqual(wallet.sendAmountSats, returns ? 7000 : 6007, name)
                XCTAssertEqual(app.scannedLightningInvoice == nil, isExpired, name)
                XCTAssertEqual(shownToasts.isEmpty, !fails, name)
                XCTAssertEqual(path, !fails && operation == .manualUtxos ? [.utxoSelection] : [], name)
                XCTAssertEqual(sheets.activeSheetConfiguration == nil, fails && isExpired && operation == .selection, name)
                if !fails, operation == .selection {
                    XCTAssertNotNil(wallet.selectedUtxos)
                    XCTAssertEqual(Set(wallet.feeAmounts), [6007], name)
                }
            }
        }
    }

    /// A code whose invoice names no amount and whose address asks for 6,007 sats. 3,000 are entered, Savings is picked on
    /// Amount, and Confirm goes back to Spending before Back. Then Send moves it to Savings itself while another amount is typed.
    func testBackFromConfirmAmountShowsWhatTheSourcePickedTherePays() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        SettingsViewModel.shared.coinSelectionMethod = .autopilot
        let wallet = ControlledSendWallet(operation: .fee)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "code-invoice", paymentHash: Data(), amountSatoshis: 0,
            timestampSeconds: UInt64(Date().timeIntervalSince1970), expirySeconds: 3600, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.selectedWalletToPayFrom = .lightning
        wallet.selectedFeeRateSatsPerVByte = 2
        let navigation = SendConfirmationTestNavigation()
        navigation.path = []
        navigation.flow.rootOverride = .amount
        let keypad = navigation.flow.amountInput(for: app.sendStateGeneration)
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        let window = host(
            app: app, wallet: wallet, sheets: sheets,
            path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation
        )
        defer {
            close(window)
            ToastWindowManager.shared.hideToast()
        }
        try await navigation.waitForAppearance(.amount)

        // What Amount does as Savings is picked there, and its Continue
        wallet.sendAmountSats = 3000
        SendAmountView.selectWallet(of: .savings, app: app, wallet: wallet)
        try keypad.updateFromSats(XCTUnwrap(app.takeSwitchedAmount()), currency: currency)
        XCTAssertEqual(keypad.amountSats, 6007)
        navigation.flow.amountNavigationPath.wrappedValue.append(.confirm)
        try await navigation.waitForAppearance(.confirm)
        app.payFromSpending(wallet)
        XCTAssertEqual(wallet.sendAmountSats, 3000)

        navigation.path.removeLast()
        try await navigation.waitForAppearance(.amount)

        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertEqual(keypad.amountSats, 3000)
        XCTAssertEqual(wallet.sendAmountSats, 3000)

        wallet.sendAmountSats = 6007
        keypad.updateFromSats(8000, currency: currency)
        app.payOnchain(from: wallet)

        await waitUntil { keypad.amountSats == 6007 }
        XCTAssertEqual(keypad.amountSats, 6007)
        XCTAssertEqual(wallet.sendAmountSats, 6007)
    }

    func testSwitchingFromLightningBackToSavingsLoadsTheRateOfTheSpeedItNames() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        SettingsViewModel.shared.coinSelectionMethod = .autopilot
        let wallet = ControlledSendWallet(operation: .selection)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        // Lightning was picked after a faster speed, whose rate is still there
        wallet.selectedSpeed = .instant
        wallet.selectedFeeRateSatsPerVByte = 10
        let window = host(app: app, wallet: wallet, sheets: sheets, path: .constant([]))
        defer { close(window) }
        try await Task.sleep(for: .milliseconds(100))

        app.selectedWalletToPayFrom = .onchain
        try await waitFor(wallet.started)
        wallet.resume()
        try await waitFor(wallet.finished)

        XCTAssertEqual(wallet.selectedSpeed, SettingsViewModel.shared.defaultTransactionSpeed)
        // What the test wallet loads
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2)
        XCTAssertEqual(wallet.feeRateSpeeds, [SettingsViewModel.shared.defaultTransactionSpeed])
    }

    /// Fee and Speed selects the instant speed for Spending, also when it is left without a pick. The rate loads after the
    /// switch, and a device that can't pay the fee at it leaves the review open for another source.
    func testSwitchingFromLightningStraightToAHardwareWalletPaysAtAnOnchainSpeed() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let wallet = ControlledSendWallet(operation: .fee)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        wallet.selectedSpeed = .instant
        wallet.selectedFeeRateSatsPerVByte = 10
        let funding = MockHwFunding()
        funding.composeError = MockHwFunding.TestError()
        let hwSend = HwSendCoordinator(signerFactory: { _, address, rate in
            HwFundingSigner(funding: funding, connecting: MockHwConnecting(), feeRateProvider: { rate },
                            addressProvider: { address }, timeouts: (5, 5, 5))
        }, retainedSends: .inMemory())
        ToastWindowManager.shared.hideToast()
        let window = host(app: app, wallet: wallet, sheets: sheets, path: .constant([]), hwSend: hwSend)
        defer {
            wallet.resume()
            close(window)
            ToastWindowManager.shared.hideToast()
        }
        try await Task.sleep(for: .milliseconds(100))

        hwSend.selectWallet("trezor:test-wallet", initialAvailableSats: 1_000_000)
        app.payOnchain(from: wallet)
        try await waitFor(wallet.started)
        try await Task.sleep(for: .milliseconds(100))
        wallet.resume()

        // What the test wallet loads
        await waitUntil { wallet.selectedFeeRateSatsPerVByte == 2 }
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2)
        XCTAssertEqual(wallet.selectedSpeed, SettingsViewModel.shared.defaultTransactionSpeed)
        await waitUntil { ToastWindowManager.shared.currentToast != nil }
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.title, t("other__try_again"))
        XCTAssertEqual(funding.estimateCalls.map(\.satsPerVByte), [2])
        XCTAssertNotNil(sheets.activeSheetConfiguration, "Another source can still be picked")
    }

    /// The switch to a hardware wallet ends the load the switch to Savings started, and its review loads none of its own.
    func testSwitchingOnToAHardwareWalletWhileTheSavingsRateLoadsStillLoadsARate() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let wallet = ControlledSendWallet(operation: .fee)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 6007
        wallet.selectedSpeed = .instant
        wallet.selectedFeeRateSatsPerVByte = 10
        let hwSend = HwSendCoordinator(retainedSends: .inMemory())
        let window = host(app: app, wallet: wallet, sheets: sheets, path: .constant([]), hwSend: hwSend)
        defer {
            wallet.resume()
            close(window)
        }
        try await Task.sleep(for: .milliseconds(100))

        app.selectedWalletToPayFrom = .onchain
        try await waitFor(wallet.started)
        XCTAssertNil(wallet.selectedFeeRateSatsPerVByte)
        hwSend.selectWallet("trezor:test-wallet", initialAvailableSats: 1_000_000)

        await waitUntil { wallet.selectedFeeRateSatsPerVByte != nil }
        XCTAssertEqual(wallet.selectedFeeRateSatsPerVByte, 2)
        let defaultSpeed = SettingsViewModel.shared.defaultTransactionSpeed
        XCTAssertEqual(wallet.feeRateSpeeds, [defaultSpeed, defaultSpeed])
    }

    /// Its fee is fixed by the signature, so no rate is missing. Confirm finds the signed payment only after it is on screen.
    func testAFailedFeeRateIsToldOnlyOnceAHardwareWalletHoldsNoSignedPayment() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let walletId = "trezor:test-wallet"
        for isSigned in [true, false] {
            let wallet = ControlledSendWallet(operation: .selection)
            try? await wallet.loadFeeRateWithRetry(speed: .normal, retryDelay: .zero, fetch: { _ in throw URLError(.notConnectedToInternet) })
            XCTAssertTrue(wallet.feeRateLoadFailed)
            let app = AppViewModel()
            let sheets = SheetViewModel()
            sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
            app.scannedOnchainInvoice = invoice
            app.selectedWalletToPayFrom = .onchain
            wallet.sendAmountSats = 6007
            let retainedSends = HwRetainedSendService.inMemory()
            if isSigned {
                _ = try await retainedSends.retain(HwRetainedSend(
                    walletId: walletId, address: invoice.address, sats: 6007, serializedTx: "aabb", miningFeeSats: 141, feeRate: 2.5,
                    totalSpent: 6148
                ))
            }
            let hwSend = HwSendCoordinator(walletId: walletId, retainedSends: retainedSends)
            ToastWindowManager.shared.hideToast()
            var shownToasts: [Bitkit.Toast] = []
            let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0) }
            let window = host(app: app, wallet: wallet, sheets: sheets, path: .constant([]), hwSend: hwSend)
            defer {
                close(window)
                subscription.cancel()
                ToastWindowManager.shared.hideToast()
            }

            await waitUntil { isSigned ? hwSend.previewFeeSats == 141 : !shownToasts.isEmpty }

            XCTAssertEqual(hwSend.previewFeeSats, isSigned ? 141 : 0)
            XCTAssertEqual(shownToasts.map(\.title), isSigned ? [] : [t("wallet__send_fee_rate_unavailable_title")])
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
            try await waitFor(wallet.started)
            guard wallet.preparationCount > 0 else { continue }
            wallet.resume()
            try await waitFor(wallet.finished, wallet.coinPrepared)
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

    /// They are paid from Savings, though the invoice is still on review.
    func testTheSpeedsOfACodeArePricedForTheAmountItsAddressAsksFor() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        FeeEstimatesManager().devOverrideFeeEstimates = true
        let wallet = ControlledSendWallet(operation: .selection)
        let app = AppViewModel()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = invoice
        app.scannedLightningInvoice = linkInvoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = 7000
        wallet.selectedFeeRateSatsPerVByte = 2
        let navigation = SendConfirmationTestNavigation()
        let window = host(app: app, wallet: wallet, sheets: sheets,
                          path: Binding(get: { navigation.path }, set: { navigation.path = $0 }), navigation: navigation)
        defer { close(window) }
        try await navigation.waitForAppearance(.confirm)

        for route in [SendRoute.feeRate, .feeCustom] {
            wallet.feeAmounts = []
            navigation.path.append(route)
            try await navigation.waitForAppearance(route)
            await waitUntil { !wallet.feeAmounts.isEmpty }
            XCTAssertEqual(Set(wallet.feeAmounts), [6007], "\(route)")
        }
        XCTAssertEqual(wallet.sendAmountSats, 7000)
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
            try await waitFor(wallet.started)

            navigation.path.append(.tag)
            try await navigation.waitForAppearance(.tag)
            wallet.resume()
            try await waitFor(wallet.finished)
            XCTAssertTrue(wallet.wasCancelled)
            XCTAssertNil(wallet.selectedUtxos)
            XCTAssertEqual(wallet.preparationCount, 1)
            XCTAssertEqual(navigation.path, [.confirm, .tag])

            // The resumed preparation waits until the pop back from tags has settled, so its push never overlaps that transition.
            navigation.path.removeLast()
            try await navigation.waitForAppearance(.confirm)
            try await waitFor(wallet.resumedStarted)
            XCTAssertEqual(wallet.preparationCount, 2)
            wallet.resume()
            try await waitFor(wallet.coinPrepared)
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
        try await waitFor(wallet.started)
        wallet.resume()
        try await waitFor(wallet.finished)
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

    // MARK: The first payment of a subscription

    private func firstPayment() throws -> SubscriptionFirstPayment {
        let startMs = Date().paykitMs
        return try SubscriptionFirstPayment(XCTUnwrap(PaykitSubscription(RecurringRequest(
            id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 2500), paymentReference: "Gym", proposalExpiresAtMs: nil, acceptanceCreatedAtMs: nil,
            status: .open, recurrence: Recurrence(every: 1, unit: .month, anchor: startMs, startsAt: startMs, endsAt: nil), periods: []
        ), payee: "pubkycontact")), request: XCTUnwrap(onchainRequest().incomingPaymentRequest).id)
    }

    func testAFirstPaymentIsMadeOnceAndGoesToTheUserWhenItCant() async throws {
        let paid = try firstPayment()
        var payments = 0
        for _ in 0 ..< 2 {
            await paid.pay(if: true) { payments += 1 }
        }
        XCTAssertEqual(payments, 1, "A review that is built again doesn't pay again")
        XCTAssertTrue(paid.isAutomatic, "The review stays covered until the end screen is up")

        let (refused, stopped, picking) = try (firstPayment(), firstPayment(), firstPayment())
        await refused.pay(if: false) { payments += 1 }
        await stopped.pay(if: true) { throw CancellationError() }
        picking.opened(.confirm)
        XCTAssertTrue(picking.isAutomatic)
        picking.opened(.amount)
        await picking.pay(if: true) { payments += 1 }
        XCTAssertEqual(payments, 1)
        XCTAssertEqual([refused, stopped, picking].map(\.isAutomatic), [false, false, false])
    }

    func testAFirstPaymentStartsByItselfOnlyWithCoinsBitkitPicks() async throws {
        requirePinForPayments()
        for (isManual, isFirst) in [(false, true), (true, true), (false, false)] {
            SettingsViewModel.shared.coinSelectionMethod = isManual ? .manual : .autopilot
            let wallet = ControlledSendWallet(operation: isManual ? .manualUtxos : .selection)
            wallet.spendableOnchainBalanceSats = 1_000_000
            let setup = SendConfirmationTestSetup()
            let payment = isFirst ? try firstPayment() : nil
            let window = hostSavingsRequest(wallet: wallet, setup: setup, firstPayment: payment)
            defer { close(window) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(setup.pinChecks.isEmpty)

            setup.isPending = false
            try await waitFor(wallet.started)
            XCTAssertTrue(setup.pinChecks.isEmpty, "Its coins and fee come first")
            wallet.resume()
            try await waitFor(wallet.finished)
            await waitUntil { !setup.pinChecks.isEmpty || payment?.isAutomatic != true }
            try await Task.sleep(for: .milliseconds(200))

            XCTAssertEqual(setup.pinChecks, isFirst && !isManual ? [false] : [], "Manual: \(isManual), first: \(isFirst)")
            XCTAssertNotEqual(payment?.isAutomatic, true, "The review is the user's once the PIN was refused or coins are to be picked")
        }
    }

    func testAFirstPaymentOpenedWhileTheWalletStartsGoesOutOnceThereIsAWayToPay() async throws {
        requirePinForPayments()
        let wallet = ControlledSendWallet(operation: .selection)
        wallet.nodeLifecycleState = .running
        wallet.hasSyncedOnchainSinceStart = false
        wallet.spendableOnchainBalanceSats = 0
        let setup = SendConfirmationTestSetup()
        let payment = try firstPayment()
        let window = hostSavingsRequest(wallet: wallet, setup: setup, firstPayment: payment)
        defer { close(window) }
        setup.isPending = false
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(payment.isAutomatic, "Nothing is known yet that the user has to see")
        XCTAssertNil(ToastWindowManager.shared.currentToast)
        XCTAssertTrue(setup.pinChecks.isEmpty)

        wallet.spendableOnchainBalanceSats = 1_000_000
        wallet.hasSyncedOnchainSinceStart = true
        try await waitFor(wallet.started)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(payment.isAutomatic)
        XCTAssertTrue(setup.pinChecks.isEmpty, "Its coins and fee come first")
        wallet.resume()
        await waitUntil { !setup.pinChecks.isEmpty || !payment.isAutomatic }
        XCTAssertEqual(setup.pinChecks, [false])
    }

    func testAFirstPaymentThatWasRefusedStaysWithTheUserWhenThereIsAWayLater() async throws {
        requirePinForPayments()
        for isStillPreparing in [true, false] {
            let wallet = ControlledSendWallet(operation: isStillPreparing ? .selection : .fee)
            wallet.nodeLifecycleState = .running
            wallet.spendableOnchainBalanceSats = 0
            let setup = SendConfirmationTestSetup()
            let payment = try firstPayment()
            let window = hostSavingsRequest(wallet: wallet, setup: setup, firstPayment: payment)
            defer { close(window) }
            setup.isPending = false
            await waitUntil { !payment.isAutomatic }
            XCTAssertFalse(payment.isAutomatic, "Still preparing: \(isStillPreparing)")
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteBalanceToast")
            try await Task.sleep(for: .milliseconds(200))

            wallet.feeUtxos = nil
            wallet.spendableOnchainBalanceSats = 1_000_000
            wallet.resume()
            await waitUntil { wallet.feeUtxos != nil }
            XCTAssertNotNil(wallet.feeUtxos, "The review shows the way there is now")
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(setup.pinChecks.isEmpty, "The user was told, and swipes. Still preparing: \(isStillPreparing)")
        }
    }

    func testAPaymentFromSpendingWaitsForItsRouteAndFee() async throws {
        requirePinForPayments()
        let wallet = ControlledSendWallet(operation: .fee)
        wallet.spendableOnchainBalanceSats = 0
        wallet.totalLightningSats = 100_000
        let app = AppViewModel()
        let setup = SendConfirmationTestSetup()
        let router = HeldRouter()
        let payment = try firstPayment()
        let window = hostSavingsRequest(app: app, wallet: wallet, setup: setup, firstPayment: payment, router: router.route)
        defer { close(window) }
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: realAddress)
        app.paykitRoute = PaykitRouteUi(endpoints: [endpoint], offersSparkLeg: true)
        setup.isPending = false
        await waitUntil { router.asks == 1 }
        XCTAssertEqual(router.asks, 1)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)

        // The review is prepared again while the first answer is still to come.
        setup.isPending = true
        try await Task.sleep(for: .milliseconds(100))
        setup.isPending = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(payment.isAutomatic, "There is no way to pay and no fee to approve yet")

        router.answer(.success(.service(leg: ServiceRouteLeg(
            service: SparkManager.routeService, endpoint: endpoint, delivered: .sats(2500), debit: .sats(2800), atomicity: "trusted",
            validUntilUnix: UInt64(Date().timeIntervalSince1970) + 600
        ))))
        await waitUntil { !setup.pinChecks.isEmpty || !payment.isAutomatic }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(setup.pinChecks.isEmpty, "Its fee was not in what the user swiped on")
        XCTAssertFalse(payment.isAutomatic, "The review is the user's")
        XCTAssertEqual(app.paykitRoute?.totalFeeSat, 300)
    }

    func testAFirstPaymentOverLightningGoesOutByItself() async throws {
        requirePinForPayments()
        let wallet = ControlledSendWallet(operation: .fee)
        wallet.spendableOnchainBalanceSats = 0
        wallet.totalLightningSats = 100_000
        wallet.maxSendLightningSats = 100_000
        let app = AppViewModel()
        let setup = SendConfirmationTestSetup()
        let router = HeldRouter()
        let payment = try firstPayment()
        let window = hostSavingsRequest(app: app, wallet: wallet, setup: setup, firstPayment: payment, router: router.route)
        defer { close(window) }
        app.contactPaymentContext = onchainRequest(isQuoted: false, lightning: .bolt11(2500), address: realAddress)
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "test-invoice", paymentHash: Data(), amountSatoshis: 2500, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.selectedWalletToPayFrom = .lightning
        app.paykitPaymentTerms = app.paykitDestination
        app.paykitReviewedAmount = app.paykitPaymentTerms?.price
        setup.isPending = false
        await waitUntil { router.asks == 1 }
        router.answer(.success(.direct(endpoint: PaykitEndpoint(methodId: PaykitBitcoin.lightningBolt11, value: "test-invoice"))))
        await waitUntil { !setup.pinChecks.isEmpty || !payment.isAutomatic }
        XCTAssertEqual(setup.pinChecks, [false])
    }

    func testAFirstPaymentThroughASwapWaitsForItsOwnSwipe() async throws {
        requirePinForPayments()
        let wallet = ControlledSendWallet(operation: .fee)
        wallet.spendableOnchainBalanceSats = 0
        wallet.totalLightningSats = 100_000
        let app = AppViewModel()
        let setup = SendConfirmationTestSetup()
        let payment = try firstPayment()
        let window = hostSavingsRequest(app: app, wallet: wallet, setup: setup, firstPayment: payment)
        defer { close(window) }
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: realAddress)
        app.paykitSwapRoute = PaykitSwapRoute(endpoint: endpoint, quote: PubkySwapRouteQuote(
            providerPubky: "provider", quoteId: "quote-1", endpoint: endpoint, deliveredSat: 2500, lockSat: 2500, debitSat: 2800,
            serviceFeeSat: 300, providerOnchainFeeSat: 0, claimFeeSat: 0, totalFeeSat: 300, atomicity: "",
            validUntilUnix: UInt64(Date().timeIntervalSince1970) + 600, providersQuoted: 1
        ))
        app.selectedWalletToPayFrom = .lightning
        setup.isPending = false
        await waitUntil { !setup.pinChecks.isEmpty || !payment.isAutomatic }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(setup.pinChecks.isEmpty)
        XCTAssertFalse(payment.isAutomatic)
    }

    /// Which source a request starts on depends on what Savings can send, and reading that takes a moment.
    func testSpendingPickedWhileTheSourceIsWorkedOutIsAskedForItsRouteOnce() async throws {
        let wallet = ControlledSendWallet(operation: .fee)
        wallet.spendableOnchainBalanceSats = 0
        wallet.totalLightningSats = 100_000
        let (app, setup, router) = (AppViewModel(), SendConfirmationTestSetup(), HeldRouter())
        wallet.whileCalculatingMax = { app.selectedWalletToPayFrom = .lightning }
        let window = hostSavingsRequest(app: app, wallet: wallet, setup: setup, firstPayment: nil, router: router.route)
        defer { close(window) }
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: realAddress)
        app.paykitRoute = PaykitRouteUi(endpoints: [endpoint], offersSparkLeg: true)

        setup.isPending = false
        await waitUntil { router.asks > 0 }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(router.asks, 1)
        router.answer(.success(.service(leg: ServiceRouteLeg(
            service: SparkManager.routeService, endpoint: endpoint, delivered: .sats(2500), debit: .sats(2800), atomicity: "trusted",
            validUntilUnix: UInt64(Date().timeIntervalSince1970) + 600
        ))))
        await waitUntil { app.paykitRoute?.serviceLeg != nil }
        XCTAssertEqual(app.paykitRoute?.totalFeeSat, 300)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    /// From goes from a hardware wallet to Savings only through Spending, which asks for its own route on the way.
    func testSavingsHasItsRouteAfterAHardwareWalletPickedWhileTheSourceWasWorkedOut() async throws {
        for isSpendingRefused in [false, true] {
            let name = isSpendingRefused ? "Spending refused" : "Spending not answered"
            let wallet = ControlledSendWallet(operation: .fee)
            wallet.spendableOnchainBalanceSats = 0
            wallet.totalLightningSats = 100_000
            let (app, setup, router) = (AppViewModel(), SendConfirmationTestSetup(), HeldRouter())
            let hwSend = hardwareSend()
            var hasPicked = false
            wallet.whileCalculatingMax = {
                guard !hasPicked else { return }
                hasPicked = true
                hwSend.selectWallet("trezor:test-wallet", initialAvailableSats: 1_000_000)
            }
            var asked: [PaykitRouteService.Source] = []
            var path: [SendRoute] = []
            ToastWindowManager.shared.hideToast()
            let window = hostSavingsRequest(
                app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: nil, hwSend: hwSend,
                router: {
                    asked.append($2)
                    return try await router.route($0, $1, $2, $3, $4)
                }
            )
            defer { close(window); wallet.resume(); ToastWindowManager.shared.hideToast() }
            let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: realAddress)
            app.paykitRoute = PaykitRouteUi(endpoints: [endpoint], offersSparkLeg: true)

            setup.isPending = false
            await waitUntil { router.asks == 1 }
            XCTAssertTrue(hwSend.isActive, name)
            XCTAssertEqual(app.selectedWalletToPayFrom, .onchain, name)
            router.answer(.success(.direct(endpoint: endpoint)))
            try await Task.sleep(for: .milliseconds(200))

            hwSend.selectWallet(nil)
            app.selectedWalletToPayFrom = .lightning
            await waitUntil { asked.last == .spending }
            if isSpendingRefused {
                let unreadable = PaykitEndpoint(methodId: PaykitBitcoin.lightningLnurl, value: "unreadable")
                router.answer(.success(.direct(endpoint: unreadable)))
                await waitUntil { ToastWindowManager.shared.currentToast != nil }
                XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteNoneToast", name)
            }
            app.selectedWalletToPayFrom = .onchain
            try await Task.sleep(for: .milliseconds(200))
            router.answer(.success(.none(reason: "")))
            // Asked again only if Savings still waited for its route.
            wallet.spendableOnchainBalanceSats = 1_000_000
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertEqual(asked, [.savings, .spending], name)
            XCTAssertEqual(app.selectedWalletToPayFrom, .onchain, name)
            XCTAssertEqual(path, [], name)
        }
    }

    func testASavingsRouteThatWasRefusedDoesNotCountWhileAHardwareWalletPays() async throws {
        let wallet = ControlledSendWallet(operation: .fee)
        wallet.spendableOnchainBalanceSats = 0
        let (app, setup, router) = (AppViewModel(), SendConfirmationTestSetup(), HeldRouter())
        let hwSend = hardwareSend()
        ToastWindowManager.shared.hideToast()
        let window = hostSavingsRequest(app: app, wallet: wallet, setup: setup, firstPayment: nil, hwSend: hwSend, router: router.route)
        defer { close(window); wallet.resume(); ToastWindowManager.shared.hideToast() }
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: realAddress)
        app.paykitRoute = PaykitRouteUi(endpoints: [endpoint], offersSparkLeg: false)
        setup.isPending = false
        for asks in 1 ... 2 {
            await waitUntil { router.asks == asks }
            router.answer(.success(.none(reason: "")))
        }
        await waitUntil { ToastWindowManager.shared.currentToast?.accessibilityIdentifier == "PaykitRouteBalanceToast" }
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, "PaykitRouteBalanceToast")

        hwSend.selectWallet("trezor:test-wallet", initialAvailableSats: 1_000_000)
        try await Task.sleep(for: .milliseconds(200))
        wallet.spendableOnchainBalanceSats = 1_000_000
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(router.asks, 2)

        // The balance that changed meanwhile counts once Savings pays again.
        hwSend.selectWallet(nil)
        await waitUntil { router.asks == 3 }
        XCTAssertEqual(router.asks, 3)
        router.answer(.success(.direct(endpoint: endpoint)))
    }

    /// The first payment only stands in for the swipe, which a test can't make.
    func testAPaymentWhoseNewRouteNeverComesPaysNothingAndLeavesSendUsable() async throws {
        requirePinForPayments(false)
        let wallet = ControlledSendWallet(operation: .selection)
        wallet.spendableOnchainBalanceSats = 1_000_000
        wallet.totalLightningSats = 100_000
        let (app, setup, paykit, router) = (AppViewModel(), SendConfirmationTestSetup(), AnsweringHost(), HeldRouter())
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: "btc-regtest-p2wpkh", payload: realAddress, amountValue: "0.000025", rail: .onchain, createdAtMs: 1
        )
        attempt.state = .failed
        attempt.viaSpending = true
        attempt.failureReason = PaykitPaymentRefusal.routeChanged.rawValue
        paykit.answer = .success(PaykitPayment(result: .outcome(.failed(attemptId: "a1", reason: "route")), attempt: attempt))
        var path: [SendRoute] = []
        var isSubmitting = false
        let window = try hostSavingsRequest(
            app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup,
            isSubmittingPayment: Binding(get: { isSubmitting }, set: { isSubmitting = $0 }), firstPayment: firstPayment(), paykit: paykit,
            router: router.route
        )
        defer { close(window) }
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: realAddress)
        // The payment goes out from Savings by itself, and Paykit answers that the way from Spending it was made with is gone.
        app.paykitRoute = PaykitRouteUi(endpoints: [endpoint], offersSparkLeg: true)
        setup.isPending = false
        await waitUntil { router.asks == 1 }
        router.answer(.success(.direct(endpoint: endpoint)))
        try await waitFor(wallet.started)
        wallet.resume()
        await waitUntil { router.asks == 2 }
        XCTAssertEqual(router.asks, 2, "The way it was reviewed with is gone")
        XCTAssertTrue(isSubmitting)
        let reviewed = app.paykitRoute

        router.answer(.failure(PaykitRouteTimedOut()))
        await waitUntil { !isSubmitting }

        XCTAssertFalse(isSubmitting)
        XCTAssertEqual(paykit.paid.count, 1, "Nothing is paid again")
        XCTAssertEqual(app.paykitRoute, reviewed)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        guard case .failure = path.last else { return XCTFail("The user sees that it failed: \(path)") }
    }

    func testAFirstPaymentWhoseReviewIsPreparedAgainIsStillLeftToTheLnurlsScreen() async throws {
        requirePinForPayments()
        let wallet = ControlledSendWallet(operation: .fee)
        let lnurl = "https://example.com/pay"
        let app = AppViewModel()
        app.contactPaymentContext = onchainRequest(isQuoted: false, lightning: .lnurl(2500), address: realAddress, lnurl: lnurl)
        app.selectedWalletToPayFrom = .lightning
        app.lnurlPayData = lnurlPayData(lnurl)
        wallet.sendAmountSats = 2500
        let (setup, payment, router) = try (SendConfirmationTestSetup(), firstPayment(), HeldRouter())
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        var path: [SendRoute] = []
        let window = host(
            app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment,
            router: router.route
        )
        defer { close(window) }
        setup.isPending = false
        await waitUntil { router.asks == 1 }

        // The first answer is still to come.
        setup.isPending = true
        try await Task.sleep(for: .milliseconds(100))
        setup.isPending = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(router.asks, 1)
        router.answer(.success(.direct(endpoint: PaykitEndpoint(methodId: PaykitBitcoin.lightningLnurl, value: lnurl))))
        await waitUntil { !path.isEmpty }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(path, [.lnurlPayConfirm])
        XCTAssertTrue(payment.isAutomatic, "The LNURL's own screen makes it")
        XCTAssertTrue(setup.pinChecks.isEmpty)
    }

    func testAFirstPaymentThatPaysAnLnurlFromTheStartIsLeftToTheLnurlsScreen() async throws {
        requirePinForPayments()
        let wallet = ControlledSendWallet(operation: .fee)
        wallet.maxSendLightningSats = 50000
        let lnurl = "https://example.com/pay"
        let app = AppViewModel()
        app.contactPaymentContext = onchainRequest(isQuoted: false, lightning: .lnurl(2500), address: realAddress, lnurl: lnurl)
        app.selectedWalletToPayFrom = .lightning
        app.lnurlPayData = lnurlPayData(lnurl)
        wallet.sendAmountSats = 2500
        let setup = SendConfirmationTestSetup()
        let payment = try firstPayment()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        var path: [SendRoute] = []
        let window = host(
            app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment
        )
        defer { close(window) }

        setup.isPending = false
        await waitUntil { !path.isEmpty }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(path, [.lnurlPayConfirm])
        XCTAssertTrue(payment.isAutomatic, "The LNURL's own screen makes it")
        XCTAssertTrue(setup.pinChecks.isEmpty)
    }

    func testAFirstPaymentThatTurnsOutToPayAnLnurlIsLeftToTheLnurlsScreen() async throws {
        requirePinForPayments()
        let wallet = ControlledSendWallet(operation: .fee)
        wallet.nodeLifecycleState = .starting
        wallet.maxSendLightningSats = 0
        let lnurl = "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserxfq5fns"
        let app = AppViewModel()
        app.contactPaymentContext = onchainRequest(isQuoted: false, lightning: .lnurl(2500), address: realAddress, lnurl: lnurl)
        app.selectedWalletToPayFrom = .lightning
        app.lnurlPayData = lnurlPayData(lnurl)
        wallet.sendAmountSats = 2500
        let setup = SendConfirmationTestSetup()
        let payment = try firstPayment()
        let sheets = SheetViewModel()
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        var path: [SendRoute] = []
        let window = host(
            app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment
        )
        defer { close(window) }
        setup.isPending = false
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(path, [])

        wallet.maxSendLightningSats = 50000
        wallet.nodeLifecycleState = .running
        await waitUntil { !path.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(path, [.lnurlPayConfirm])
        XCTAssertTrue(payment.isAutomatic, "The LNURL's own screen makes it")
        XCTAssertTrue(setup.pinChecks.isEmpty)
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

    /// The sheet of the first payment is still there when a link's payment is, and for as long as it slides out.
    func testALinkOpenedWhileAFirstPaymentWaitsForSavingsIsLeftToItsOwnReview() async throws {
        for link in [Link.invoice, .lnurl] {
            requirePinForPayments(false)
            let wallet = savingsWallet()
            wallet.hasSyncedOnchainSinceStart = false
            let (app, sheets, setup, payment) = try (linkApp(link), SheetViewModel(), SendConfirmationTestSetup(), firstPayment())
            var path: [SendRoute] = []
            let window = hostSavingsRequest(
                app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment
            )
            defer { close(window) }
            setup.isPending = false
            try await Task.sleep(for: .milliseconds(300))
            wallet.resume()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(payment.isAutomatic, "\(link): it waits")

            try await open(link, in: app, sheets: sheets)
            await waitUntil { !payment.isAutomatic && !sheets.isReplacingSheet }
            wallet.hasSyncedOnchainSinceStart = true
            try await Task.sleep(for: .milliseconds(500))

            XCTAssertEqual(wallet.paidInvoices, [], "\(link)")
            XCTAssertEqual(path, [], "\(link)")
            XCTAssertFalse(payment.isAutomatic, "\(link)")
            try await assertReviewed(link, in: app, wallet: wallet, sheets: sheets)
        }
    }

    func testALinkOpenedWhileAFirstPaymentAsksForThePinIsLeftToItsOwnReview() async throws {
        for link in [Link.invoice, .lnurl] {
            requirePinForPayments()
            let wallet = savingsWallet()
            let (app, sheets, setup, payment) = try (linkApp(link), SheetViewModel(), SendConfirmationTestSetup(), firstPayment())
            let paykit = AnsweringHost()
            setup.answerPin = { [self] in
                do { try await open(link, in: app, sheets: sheets) } catch { XCTFail("\(link): \(error)") }
                return true
            }
            var path: [SendRoute] = []
            let window = hostSavingsRequest(
                app: app, wallet: wallet, sheets: sheets, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment,
                paykit: paykit
            )
            defer { close(window) }
            setup.isPending = false
            try await waitFor(wallet.started)
            wallet.resume()
            await waitUntil { !payment.isAutomatic && !sheets.isReplacingSheet }
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertEqual(setup.pinChecks.count, 1, "\(link)")
            XCTAssertEqual(wallet.paidInvoices, [], "\(link)")
            XCTAssertTrue(paykit.paid.isEmpty, "\(link)")
            XCTAssertEqual(path, [], "\(link)")
            XCTAssertFalse(payment.isAutomatic, "\(link)")
            try await assertReviewed(link, in: app, wallet: wallet, sheets: sheets)
        }
    }

    /// The first payment only stands in for the swipe, which a test can't make.
    func testALinkOpenedWhileASwipeIsCheckedShowsNoEarlierSendOrWarningOfItsOwn() async throws {
        let link = LightningInvoice(
            bolt11: "lnbcrt-link", paymentHash: Data(repeating: 9, count: 32), amountSatoshis: 7000, timestampSeconds: 0, expirySeconds: 0,
            isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
        )
        let activity = Bitkit.CoreService.shared.activity
        let id = link.paymentHash.hex
        try await activity.insert(.lightning(LightningActivity(
            walletId: WalletScope.default, id: id, txType: .sent, status: .succeeded, value: 7000, fee: nil, invoice: link.bolt11,
            message: "", timestamp: 1, preimage: nil, contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
        )))
        addTeardownBlock { _ = try await activity.delete(id: id) }

        for isHardware in [false, true] {
            let name = isHardware ? "while the hardware wallet's earlier send is read" : "while the fee rate loads"
            requirePinForPayments(false)
            let wallet = savingsWallet()
            // The link asks for more than half of it, which warns.
            wallet.totalLightningSats = 10000
            let (app, setup, payment) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment())
            let opensLink: @MainActor @Sendable () -> Void = {
                guard app.contactPaymentContext != nil else { return }
                app.resetSendState()
                app.scannedLightningInvoice = link
                app.selectedWalletToPayFrom = .lightning
                wallet.sendAmountSats = link.amountSatoshis
            }
            let hwSend = HwSendCoordinator(retainedSends: HwRetainedSendService(store: AnsweringRetainedSends(whileLoading: opensLink)))
            wallet.whileLoadingFeeRate = opensLink
            var path: [SendRoute] = []
            let window = hostSavingsRequest(
                app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment, hwSend: hwSend,
                ownsSend: {
                    if isHardware {
                        hwSend.selectWallet("hw1", initialAvailableSats: 1_000_000)
                    } else {
                        wallet.selectedFeeRateSatsPerVByte = nil
                    }
                    return true
                }
            )
            defer { close(window) }

            setup.isPending = false
            try await waitFor(wallet.started)
            wallet.resume()
            await waitUntil { !payment.isAutomatic }
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertNil(app.contactPaymentContext, "\(name): the link took Send over")
            XCTAssertFalse(payment.isAutomatic, "\(name): the swipe is reset")
            XCTAssertEqual(path, [], name)
            XCTAssertNil(window.rootViewController?.presentedViewController, name)
            XCTAssertEqual(wallet.paidInvoices, [], name)
        }
    }

    func testAFailedFaceIDShowsNothingOverALinkOpenedMeanwhile() async throws {
        for opensLink in [false, true] {
            requirePinForPayments()
            SettingsViewModel.shared.useBiometrics = true
            let wallet = savingsWallet()
            let (app, setup, payment) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment())
            var path: [SendRoute] = []
            let window = hostSavingsRequest(
                app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment,
                biometrics: PaymentBiometrics(isAvailable: { true }, authenticate: { [self] in
                    if opensLink {
                        take(linkInvoice, in: app, wallet: wallet)
                    }
                    return .failed(message: "Not recognized")
                })
            )
            defer { close(window) }
            setup.isPending = false
            try await waitFor(wallet.started)
            wallet.resume()
            await waitUntil { !payment.isAutomatic }
            try await Task.sleep(for: .milliseconds(500))

            XCTAssertEqual(shownAlert(window)?.message, opensLink ? nil : "Not recognized")
            XCTAssertFalse(payment.isAutomatic, "The swipe is reset")
            XCTAssertEqual(path, [])
            XCTAssertEqual(wallet.paidInvoices, [])
        }
    }

    func testSuccessfulFaceIDAfterAnAppLockCannotSubmitTheOldPayment() async throws {
        requirePinForPayments()
        SettingsViewModel.shared.useBiometrics = true
        let wallet = savingsWallet()
        let (app, setup, payment) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment())
        var checked = false
        let submission = Binding<Bool>(get: { false }, set: {
            if $0 {
                XCTFail("Submitted after app lock")
            }
        })
        let window = hostSavingsRequest(
            app: app, wallet: wallet, setup: setup, isSubmittingPayment: submission, firstPayment: payment,
            biometrics: PaymentBiometrics(isAvailable: { true }, authenticate: {
                checked = true
                app.noteAppLocked()
                app.noteAppUnlocked()
                return .success
            })
        )
        defer { close(window) }
        setup.isPending = false
        try await waitFor(wallet.started)
        wallet.resume()
        await waitUntil { checked && !payment.isAutomatic }
        XCTAssertTrue(checked)
        XCTAssertFalse(payment.isAutomatic)
        XCTAssertEqual(wallet.paidInvoices, [])
    }

    /// The first payment only stands in for the swipe, which a test can't make. Its quote is put there as the swipe starts.
    func testAQuoteThatChangesWhileThePinIsEnteredSendsNothing() async throws {
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: realAddress)
        func quote(delivered: UInt64, debit: UInt64) -> PaykitRouteUi {
            PaykitRouteUi(endpoints: [endpoint], offersSparkLeg: true, serviceLeg: ServiceRouteLeg(
                service: SparkManager.routeService, endpoint: endpoint, delivered: .sats(delivered), debit: .sats(debit),
                atomicity: "trusted", validUntilUnix: 0
            ))
        }
        let swiped = quote(delivered: 2500, debit: 2800)
        let cases: [(name: String, answered: PaykitRouteUi, isSent: Bool)] = [
            ("the fee rose", quote(delivered: 2500, debit: 2900), false),
            ("the delivered amount fell", quote(delivered: 2400, debit: 2700), false),
            ("nothing changed", swiped, true),
        ]
        for (name, answered, isSent) in cases {
            requirePinForPayments()
            let wallet = savingsWallet()
            let (app, setup, payment, paykit) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment(), AnsweringHost())
            setup.answerPin = {
                app.paykitRoute = answered
                return true
            }
            var isSubmitting = false
            var hasSubmitted = false
            var path: [SendRoute] = []
            let window = hostSavingsRequest(
                app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup,
                isSubmittingPayment: Binding(get: { isSubmitting }, set: {
                    isSubmitting = $0
                    hasSubmitted = hasSubmitted || $0
                }),
                firstPayment: payment, paykit: paykit,
                onRunChange: { isRunning in
                    if isRunning {
                        app.paykitRoute = swiped
                    }
                }
            )
            defer { close(window) }
            setup.isPending = false
            try await waitFor(wallet.started)
            wallet.resume()
            await waitUntil { !paykit.paid.isEmpty || !payment.isAutomatic }
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertEqual(setup.pinChecks.count, 1, name)
            XCTAssertEqual(paykit.paid.count, isSent ? 1 : 0, name)
            XCTAssertEqual(hasSubmitted, isSent, name)
            XCTAssertEqual(payment.isAutomatic, isSent, "A new swipe is asked for once \(name)")
            if !isSent {
                XCTAssertEqual(path, [], name)
            }
        }
    }

    func testLeavingDuringAWarningEndsTheSwipeWithoutPaying() async throws {
        requirePinForPayments(false)
        let wallet = savingsWallet()
        (wallet.spendableOnchainBalanceSats, wallet.totalOnchainSats, wallet.feeSats) = (4500, 4500, 1300)
        let (setup, payment) = try (SendConfirmationTestSetup(), firstPayment())
        let submission = Binding<Bool>(get: { false }, set: {
            if $0 {
                XCTFail("Unexpected submission")
            }
        })
        let window = hostSavingsRequest(wallet: wallet, setup: setup, isSubmittingPayment: submission, firstPayment: payment)
        defer { close(window) }
        setup.isPending = false
        try await waitFor(wallet.started)
        wallet.resume()
        await waitUntil { shownAlert(window) != nil }
        XCTAssertEqual(shownAlert(window)?.message, t("wallet__send_dialog2"))
        XCTAssertTrue(payment.isAutomatic)

        window.rootViewController = UIHostingController(rootView: Color.black)
        await waitUntil { !payment.isAutomatic }
        XCTAssertFalse(payment.isAutomatic, "The interrupted swipe leaves the next decision to the user")
    }

    func testASecondWarningDoesNotShowOverALinkOpenedDuringTheFirst() async throws {
        for opensLink in [false, true] {
            requirePinForPayments(false)
            let wallet = savingsWallet()
            // The 2,500 sats are more than half of Savings, and the fee is more than half of them.
            (wallet.spendableOnchainBalanceSats, wallet.totalOnchainSats, wallet.feeSats) = (4500, 4500, 1300)
            let (app, setup, payment) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment())
            var path: [SendRoute] = []
            let window = hostSavingsRequest(
                app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment
            )
            defer { close(window) }
            setup.isPending = false
            try await waitFor(wallet.started)
            wallet.resume()
            await waitUntil { shownAlert(window) != nil }
            XCTAssertEqual(shownAlert(window)?.message, t("wallet__send_dialog2"))
            try await Task.sleep(for: .milliseconds(500))

            if opensLink {
                take(linkInvoice, in: app, wallet: wallet)
            }
            try press(t("wallet__send_yes"), in: XCTUnwrap(shownAlert(window)))
            try await Task.sleep(for: .milliseconds(1000))

            XCTAssertEqual(shownAlert(window)?.message, opensLink ? nil : t("wallet__send_dialog3"))
            XCTAssertEqual(payment.isAutomatic, !opensLink, "The link's payment asks for a swipe")
            XCTAssertEqual(path, [])
            XCTAssertEqual(wallet.paidInvoices, [])
        }
    }

    /// The first payment only starts the swipe here. Send then holds an invoice already paid, which opens again while its
    /// earlier send is read.
    func testAnInvoiceOpenedAgainWhileItsEarlierSendIsReadGetsItsOwnReview() async throws {
        let (link, activity) = (linkInvoice, Bitkit.CoreService.shared.activity)
        let id = link.paymentHash.hex
        try await activity.insert(.lightning(LightningActivity(
            walletId: WalletScope.default, id: id, txType: .sent, status: .succeeded, value: 7000, fee: nil, invoice: link.bolt11,
            message: "", timestamp: 1, preimage: nil, contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
        )))
        addTeardownBlock { _ = try await activity.delete(id: id) }

        for opensAgain in [false, true] {
            requirePinForPayments(false)
            let wallet = savingsWallet()
            let (app, setup, payment) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment())
            wallet.whileLoadingFeeRate = { [self] in
                guard app.contactPaymentContext != nil else { return }
                app.contactPaymentContext = nil
                app.scannedOnchainInvoice = nil
                app.scannedLightningInvoice = link
                app.selectedWalletToPayFrom = .lightning
                wallet.sendAmountSats = link.amountSatoshis
                if opensAgain {
                    // Runs once the read lets the main thread go.
                    Task { take(link, in: app, wallet: wallet) }
                }
            }
            var path: [SendRoute] = []
            let window = hostSavingsRequest(
                app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment,
                ownsSend: {
                    wallet.selectedFeeRateSatsPerVByte = nil
                    return true
                }
            )
            defer { close(window) }
            // Without a destination of the contact, the swipe has none to compare with the invoice's.
            app.contactPaymentContext?.destinations = []
            setup.isPending = false
            try await waitFor(wallet.started)
            wallet.resume()
            await waitUntil { !path.isEmpty || !payment.isAutomatic }
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertNil(app.contactPaymentContext, "Send holds the invoice")
            XCTAssertEqual(path, opensAgain ? [] : [.success(paymentId: id)])
            XCTAssertEqual(payment.isAutomatic, !opensAgain, "The invoice opened again asks for a swipe")
            XCTAssertEqual(wallet.paidInvoices, [])
        }
    }

    func testALinkOpenedWhileAHardwareWalletsEarlierSendIsReadIsNotTheOneSigned() async throws {
        for opensLink in [false, true] {
            requirePinForPayments()
            let wallet = savingsWallet()
            let (app, setup, payment) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment())
            var isConfirmed = false
            let hwSend = HwSendCoordinator(retainedSends: HwRetainedSendService(store: AnsweringRetainedSends { [self] in
                // The warnings read it too, before the PIN.
                guard isConfirmed, opensLink, app.contactPaymentContext != nil else { return }
                app.resetSendState()
                app.scannedOnchainInvoice = invoice
                app.selectedWalletToPayFrom = .onchain
                wallet.sendAmountSats = invoice.amountSatoshis
            }))
            setup.answerPin = {
                isConfirmed = true
                return true
            }
            var path: [SendRoute] = []
            let window = hostSavingsRequest(
                app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment, hwSend: hwSend,
                ownsSend: {
                    hwSend.selectWallet("hw1", initialAvailableSats: 1_000_000)
                    return true
                }
            )
            defer { close(window) }
            setup.isPending = false
            try await waitFor(wallet.started)
            wallet.resume()
            await waitUntil { !path.isEmpty || !payment.isAutomatic }
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertTrue(isConfirmed)
            let signed = path.compactMap { route in
                if case let .hardwareSign(send) = route {
                    send.address
                } else {
                    nil
                }
            }
            XCTAssertEqual(signed, opensLink ? [] : [realAddress])
            XCTAssertEqual(path.count, signed.count)
            XCTAssertEqual(payment.isAutomatic, !opensLink, "The link's payment asks for a swipe")
        }
    }

    func testAFirstPaymentThatEndsWithoutAScreenOfItsOwnIsLeftToTheUser() async throws {
        requirePinForPayments(false)
        let wallet = savingsWallet()
        let (app, setup, payment, paykit) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment(), AnsweringHost())
        paykit.answer = .success(PaykitPayment(result: .refused(code: "destination_changed"), attempt: nil))
        paykit.whilePaying = { @MainActor [self] in app.contactPaymentContext = onchainRequest(isQuoted: false, address: realAddress) }
        var path: [SendRoute] = []
        let window = hostSavingsRequest(
            app: app, wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup, firstPayment: payment, paykit: paykit
        )
        defer { close(window) }

        setup.isPending = false
        try await waitFor(wallet.started)
        wallet.resume()
        await waitUntil { !payment.isAutomatic }

        XCTAssertEqual(paykit.paid.count, 1)
        XCTAssertFalse(payment.isAutomatic, "Nothing follows this review, so it is uncovered")
        XCTAssertEqual(path, [])
    }

    /// Send closes for a request that is over once no payment is submitted, and only the new details tell why this one isn't paid.
    func testAPaymentToChangedDetailsIsSubmittedUntilTheNewOnesWereAskedFor() async throws {
        requirePinForPayments(false)
        for code in ["destination_changed", "cancelled"] {
            let wallet = savingsWallet()
            let (setup, payment, paykit) = try (SendConfirmationTestSetup(), firstPayment(), AnsweringHost())
            paykit.answer = .success(PaykitPayment(result: .refused(code: code), attempt: nil))
            var path: [SendRoute] = []
            var isSubmitting = false
            var submittedWhileAsking: [Bool] = []
            let window = hostSavingsRequest(
                wallet: wallet, path: Binding(get: { path }, set: { path = $0 }), setup: setup,
                isSubmittingPayment: Binding(get: { isSubmitting }, set: { isSubmitting = $0 }),
                firstPayment: payment, paykit: paykit, onDestinationChanged: { _ in submittedWhileAsking.append(isSubmitting) }
            )
            defer { close(window) }

            setup.isPending = false
            try await waitFor(wallet.started)
            wallet.resume()
            await waitUntil { !payment.isAutomatic || !path.isEmpty }

            XCTAssertEqual(paykit.paid.count, 1, code)
            XCTAssertEqual(submittedWhileAsking, [true], code)
            XCTAssertFalse(isSubmitting, code)
            XCTAssertEqual(path, [], "\(code): no screen offers another try")
        }
    }

    /// A contact who gets the whole balance is asked for a new amount once the fee turned out higher.
    func testAFeeAboveTheReviewedOneLeavesTheAmountOfALinkOpenedMeanwhile() async throws {
        requirePinForPayments()
        let wallet = savingsWallet()
        let (app, setup, payment, paykit) = try (AppViewModel(), SendConfirmationTestSetup(), firstPayment(), AnsweringHost())
        try PaykitRailOnchainSends.shared.save(
            "a1", PaykitRailOnchainSend(route: .savings, address: realAddress, sats: 2500, startedAt: 1, refusedFeeSats: 900)
        )
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: "btc-regtest-p2wpkh", payload: realAddress, amountValue: "0.000025", rail: .onchain, createdAtMs: 1
        )
        attempt.state = .failed
        attempt.failureReason = PaykitLivePaymentRails.feeAboveReviewed
        paykit.answer = .success(PaykitPayment(result: .outcome(.failed(attemptId: "a1", reason: "fee")), attempt: attempt))
        setup.answerPin = { [self] in
            // The first payment only stands in for the swipe, which a test can't make.
            let destinations = onchainRequest(isQuoted: false, address: realAddress).destinations
            app.contactPaymentContext = ContactPaymentContext(publicKey: "pubkycontact", destinations: destinations)
            wallet.isMaxAmountSend = true
            wallet.spendableOnchainBalanceSats = 2510
            return true
        }
        wallet.whileCalculatingMax = {
            guard paykit.paid.count == 1, wallet.sendAmountSats != 7000 else { return }
            app.resetSendState()
            wallet.sendAmountSats = 7000
        }
        let window = hostSavingsRequest(app: app, wallet: wallet, setup: setup, firstPayment: payment, paykit: paykit)
        defer { close(window) }

        setup.isPending = false
        try await waitFor(wallet.started)
        wallet.resume()
        await waitUntil { !payment.isAutomatic }

        XCTAssertEqual(paykit.paid.map(\.plan.sendMax), [true])
        XCTAssertNil(app.contactPaymentContext, "The link took Send over")
        XCTAssertEqual(wallet.sendAmountSats, 7000)
    }

    private enum Link: String {
        case invoice = "lnbcrt-link", lnurl = "https://example.com/link"
    }

    private func linkApp(_ link: Link) -> AppViewModel {
        AppViewModel(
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
                decodeInvoice: { [self] uri in
                    switch link {
                    case .invoice:
                        .lightning(invoice: LightningInvoice(
                            bolt11: uri, paymentHash: Data(repeating: 9, count: 32), amountSatoshis: 7000,
                            timestampSeconds: 0, expirySeconds: 0, isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
                        ))
                    case .lnurl: .lnurlPay(data: lnurlPayData(uri, sats: 7000))
                    }
                }
            )
        )
    }

    /// As the app opens a payment link.
    private func open(_ link: Link, in app: AppViewModel, sheets: SheetViewModel) async throws {
        try await app.handleDeepLinkData(link.rawValue)
        PaymentNavigationHelper.openPaymentSheet(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()), settings: .shared, sheetViewModel: sheets
        )
    }

    /// The link's own sheet shows its payment, which a swipe there still pays.
    private func assertReviewed(_ link: Link, in app: AppViewModel, wallet: ControlledSendWallet, sheets: SheetViewModel) async throws {
        let config = try XCTUnwrap(sheets.activeSheetConfiguration?.data as? SendConfig, "\(link)")
        XCTAssertNil(config.preparation, "\(link)")
        XCTAssertEqual(config.initialRoute, link == .invoice ? .confirm : .lnurlPayConfirm)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning, "\(link)")
        XCTAssertNil(app.contactPaymentContext, "\(link)")
        XCTAssertEqual(app.scannedLightningInvoice?.bolt11, link == .invoice ? link.rawValue : nil)
        XCTAssertEqual(app.lnurlPayData?.uri, link == .lnurl ? link.rawValue : nil)
        XCTAssertNoThrow(try app.ensurePaysReviewed(app.paykitDestination, of: app.sendStateGeneration), "\(link)")
        guard link == .invoice else { return }

        let window = host(app: app, wallet: wallet, sheets: sheets, path: .constant([]))
        defer { close(window) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(wallet.sendAmountSats, 7000)
        let text = try renderedText(window)
        XCTAssertTrue(text.contains("7000") && text.contains(t("wallet__send_swipe").lowercased()), text)
        XCTAssertEqual(wallet.paidInvoices, [])
    }

    private func savingsWallet() -> ControlledSendWallet {
        let wallet = ControlledSendWallet(operation: .selection)
        wallet.spendableOnchainBalanceSats = 1_000_000
        wallet.totalLightningSats = 1_000_000
        return wallet
    }

    private func lnurlPayData(_ uri: String, sats: UInt64? = nil) -> LnurlPayData {
        LnurlPayData(
            uri: uri, callback: "https://example.com/pay", minSendable: (sats ?? 1) * 1000, maxSendable: (sats ?? 100_000) * 1000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
    }

    /// The router takes only a real address.
    private let realAddress = "bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk"

    private var linkInvoice: LightningInvoice {
        LightningInvoice(
            bolt11: "lnbcrt-link", paymentHash: Data(repeating: 9, count: 32), amountSatoshis: 7000, timestampSeconds: 0, expirySeconds: 0,
            isExpired: false, description: nil, networkType: .regtest, payeeNodeId: nil
        )
    }

    /// Send as a link's invoice takes it over.
    private func take(_ invoice: LightningInvoice, in app: AppViewModel, wallet: WalletViewModel) {
        app.resetSendState()
        app.scannedLightningInvoice = invoice
        app.selectedWalletToPayFrom = .lightning
        wallet.sendAmountSats = invoice.amountSatoshis
    }

    private func shownAlert(_ window: UIWindow) -> UIAlertController? {
        let alert = window.rootViewController?.presentedViewController as? UIAlertController
        return alert?.isBeingDismissed == true ? nil : alert
    }

    /// A payment shows that it goes out by asking for the PIN.
    private func requirePinForPayments(_ isRequired: Bool = true) {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        ToastWindowManager.shared.hideToast()
        let settings = SettingsViewModel.shared
        let pinEnabled = settings.pinEnabled
        addTeardownBlock { @MainActor in
            settings.pinEnabled = pinEnabled
            ToastWindowManager.shared.hideToast()
        }
        settings.pinEnabled = isRequired
        settings.requirePinForPayments = true
        settings.useBiometrics = false
        settings.coinSelectionMethod = .autopilot
        // A link's payment gets a review only without it.
        settings.storeQuickpaySettings(enabled: false)
    }

    /// Of a hardware wallet whose fee is known without the device.
    private func hardwareSend() -> HwSendCoordinator {
        let (funding, connecting) = (MockHwFunding(), MockHwConnecting())
        return HwSendCoordinator(signerFactory: { _, address, rate in
            HwFundingSigner(funding: funding, connecting: connecting, feeRateProvider: { rate },
                            addressProvider: { address }, timeouts: (5, 5, 5))
        }, retainedSends: .inMemory())
    }

    /// Confirm of a contact's request for 2,500 sats that Savings pays.
    private func hostSavingsRequest(
        app: AppViewModel? = nil,
        wallet: WalletViewModel,
        sheets: SheetViewModel? = nil,
        path: Binding<[SendRoute]>? = nil,
        setup: SendConfirmationTestSetup,
        isSubmittingPayment: Binding<Bool> = .constant(false),
        firstPayment: SubscriptionFirstPayment?,
        hwSend: HwSendCoordinator? = nil,
        paykit: PaykitRequestsHost = PaykitWalletRequests.shared,
        biometrics: PaymentBiometrics = PaymentBiometrics(),
        onRunChange: @escaping (Bool) -> Void = { _ in },
        onDestinationChanged: @escaping (ContactPaymentContext) async -> Void = { _ in },
        router: @escaping PaykitRouteService.Router = PaykitRouteService.router,
        ownsSend: @escaping () -> Bool = { true }
    ) -> UIWindow {
        let (app, sheets) = (app ?? AppViewModel(), sheets ?? SheetViewModel())
        sheets.activeSheetConfiguration = SheetConfiguration(id: .send, data: nil)
        app.scannedOnchainInvoice = OnChainInvoice(address: realAddress, amountSatoshis: 2500, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .onchain
        app.contactPaymentContext = onchainRequest(isQuoted: false, address: realAddress)
        app.paykitPaymentTerms = app.paykitDestination
        app.paykitReviewedAmount = app.paykitPaymentTerms?.price
        wallet.sendAmountSats = app.paykitPaymentTerms?.units
        wallet.selectedFeeRateSatsPerVByte = 2
        var shownPath: [SendRoute] = []
        return host(
            app: app, wallet: wallet, sheets: sheets, path: path ?? Binding(get: { shownPath }, set: { shownPath = $0 }), setup: setup,
            isSubmittingPayment: isSubmittingPayment, hwSend: hwSend, firstPayment: firstPayment, paykit: paykit,
            biometrics: biometrics, onRunChange: onRunChange, onDestinationChanged: onDestinationChanged, router: router, ownsSend: ownsSend
        )
    }

    private func waitUntil(_ isDone: () -> Bool) async {
        _ = await becomesTrue(isDone)
    }

    /// Stops the test at the first of `steps` that doesn't come, as the rest of it builds on them.
    private func waitFor(_ steps: SendTestStep..., file: StaticString = #filePath, line: UInt = #line) async throws {
        for step in steps where await !becomesTrue({ step.isReached }) {
            XCTFail("Didn't come: \(step.name)", file: file, line: line)
            throw SendTestStopped()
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
        firstPayment: SubscriptionFirstPayment? = nil,
        paykit: PaykitRequestsHost = PaykitWalletRequests.shared,
        biometrics: PaymentBiometrics = PaymentBiometrics(),
        onRunChange: @escaping (Bool) -> Void = { _ in },
        onDestinationChanged: @escaping (ContactPaymentContext) async -> Void = { _ in },
        router: @escaping PaykitRouteService.Router = PaykitRouteService.router,
        ownsSend: @escaping () -> Bool = { true }
    ) -> UIWindow {
        // Confirm waits for a wallet that still starts.
        wallet.nodeLifecycleState = .running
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
                routingCacheResetAttempted: false,
                isAmountReviewRequired: Binding(
                    get: { navigation?.flow.isAmountReviewRequired ?? false },
                    set: { navigation?.flow.isAmountReviewRequired = $0 }
                ),
                amountIsRoot: navigation?.flow.rootOverride == .amount,
                isSetupPending: isSetupPending,
                firstPayment: firstPayment,
                paykit: paykit,
                biometrics: biometrics,
                onRunChange: onRunChange,
                onDestinationChanged: onDestinationChanged,
                router: router,
                ownsSend: ownsSend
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
                                SendAmountView(
                                    navigationPath: navigation.flow.amountNavigationPath,
                                    hwSend: hwSend,
                                    amountViewModel: navigation.flow.amountInput(for: app.sendStateGeneration)
                                )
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

    private enum LightningPrice {
        case bolt11(UInt64), lnurl(UInt64)
    }

    /// A request for dollars at the payee's rates, or for 2,500 sats, with what each of its endpoints costs.
    private func onchainRequest(
        isQuoted: Bool = true, onchainSats: UInt64 = 2500, lightning: LightningPrice? = nil, isHeld: Bool = false, address: String? = nil,
        lnurl: String = "https://example.com/pay"
    ) -> ContactPaymentContext {
        func destination(_ endpoint: String, _ payload: String, sats: UInt64) -> PaykitDestination {
            PaykitDestination(
                appId: Data([4]), endpoint: endpoint, payload: payload, payloadHash: Data(payload.utf8), amount: PaykitBitcoin.amount(sats: sats)
            )
        }
        var destinations = [destination("btc-regtest-p2wpkh", address ?? invoice.address, sats: onchainSats)]
        switch lightning {
        case let .bolt11(sats): destinations.append(destination(PaykitBitcoin.lightningBolt11, "test-invoice", sats: sats))
        case let .lnurl(sats): destinations.append(destination(PaykitBitcoin.lightningLnurl, lnurl, sats: sats))
        case nil: break
        }
        let request = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: isQuoted ? Amount(asset: "usd", value: "2.50") : PaykitBitcoin.amount(sats: 2500), paymentReference: "invoice-123",
                label: nil, proposalExpiresAtMs: nil, status: .open, held: isHeld ? PaykitFakeRefusal(.heldAfterRestore(record: Data([3]))) : nil,
                manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "pubkycontact"
        )
        return ContactPaymentContext(publicKey: request.payee, incomingPaymentRequest: request, destinations: destinations)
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

/// What a test waits for `ControlledSendWallet` to do.
@MainActor
private final class SendTestStep {
    let name: String
    var isReached = false

    init(_ name: String) {
        self.name = name
    }
}

private struct SendTestStopped: Error {}

/// Waits until `condition` is true. The limit counts looks and not time: a runner can stand still for seconds, and the app gets
/// nothing done meanwhile.
@MainActor
private func becomesTrue(_ condition: () -> Bool) async -> Bool {
    for _ in 0 ..< 300 {
        if condition() {
            return true
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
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

    /// Stops the test where `route` doesn't show, as the rest of it builds on that.
    func waitForAppearance(_ route: SendRoute, file: StaticString = #filePath, line: UInt = #line) async throws {
        guard await !becomesTrue({ visibleRoutes == [route] }) else { return }
        let observedRoutes = visibleRoutes
        XCTAssertEqual(observedRoutes, [route], file: file, line: line)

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
        throw SendTestStopped()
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

@MainActor
private final class ControlledSendWallet: WalletViewModel {
    enum Operation { case fee, manualUtxos, selection }

    let started = SendTestStep("Send preparation suspended")
    let finished = SendTestStep("Send preparation resumed")
    let resumedStarted = SendTestStep("Resumed send preparation suspended")
    let coinPrepared = SendTestStep("Current send coin preparation applied")
    private let operation: Operation
    private let fails: Bool
    var failsFeeCalculation: Bool
    var coins: [SpendableUtxo] = []
    private let suspendsResumedPreparation: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var wasCancelled = false
    private(set) var preparationCount = 0
    private(set) var successfulCoinPreparations = 0
    private(set) var selectedAlgorithm: CoinSelectionAlgorithm?
    var feeUtxos: [SpendableUtxo]?
    var feeAmounts: [UInt64] = []
    var feeSats: UInt64 = 10
    private(set) var routingAmounts: [UInt64?] = []
    private(set) var paidInvoices: [String] = []
    private(set) var feeRateSpeeds: [TransactionSpeed] = []
    var whileCalculatingMax: () -> Void = {}
    var whileLoadingFeeRate: @MainActor () -> Void = {}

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
        nodeLifecycleState = .running
        hasSyncedOnchainSinceStart = true
    }

    /// The tests set the balances.
    override func refreshAndSyncState() async {}

    override func setFeeRate(speed: TransactionSpeed, isCurrentSend: () -> Bool = { true }) async throws {
        feeRateSpeeds.append(speed)
        if operation == .fee {
            try await suspend()
        }
        whileLoadingFeeRate()
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        selectedFeeRateSatsPerVByte = 2
    }

    override func loadAvailableUtxos(isCurrentSend: () -> Bool = { true }) async throws {
        try await suspend()
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        successfulCoinPreparations += 1
        availableUtxos = []
        coinPrepared.isReached = true
    }

    override func setUtxoSelection(
        coinSelectionAlgorythm: CoinSelectionAlgorithm,
        isCurrentSend: () -> Bool = { true },
        listSpendable: (() async throws -> [SpendableUtxo])? = nil,
        selectForAmount: ((UInt64, UInt32, CoinSelectionAlgorithm) async throws -> [SpendableUtxo])? = nil
    ) async throws {
        selectedAlgorithm = coinSelectionAlgorythm
        if operation == .selection {
            try await suspend()
        }
        guard !Task.isCancelled, isCurrentSend() else { throw CancellationError() }
        successfulCoinPreparations += 1
        selectedUtxos = coins
        coinPrepared.isReached = true
    }

    override func calculateMaxSendableAmount(address: String, satsPerVByte: UInt32, isCurrentSend: () -> Bool = { true }) async throws -> UInt64 {
        whileCalculatingMax()
        return UInt64(max(0, spendableOnchainBalanceSats - 10))
    }

    override func calculateTotalFee(address: String, amountSats: UInt64, satsPerVByte: UInt32,
                                    utxosToSpend: [SpendableUtxo]? = nil) async throws -> UInt64
    {
        feeUtxos = utxosToSpend
        feeAmounts.append(amountSats)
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
        bolt11: String, sats: UInt64? = nil, timeoutSeconds: TimeInterval = 10, onTimeout: (@MainActor (String) -> Void)? = nil
    ) async throws -> SettledLightningPayment {
        paidInvoices.append(bolt11)
        return SettledLightningPayment(paymentHash: "synthetic", feePaidSats: 0)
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
                resumedStarted.isReached = true
            }
            return
        }
        if preparationCount == 1 {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                started.isReached = true
            }
            wasCancelled = Task.isCancelled
            finished.isReached = true
        }
        if fails {
            throw AppError(message: "UTXO selection unavailable", debugMessage: nil)
        }
    }
}
