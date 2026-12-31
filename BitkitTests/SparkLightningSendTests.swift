@testable import Bitkit
import BitkitCore
import BreezSdkSpark
import XCTest

@MainActor
final class SparkLightningSendTests: XCTestCase {
    func testLightningInvoiceOpensPaymentWhenSparkCanPay() async throws {
        var checkedAmount: UInt64?
        let app = makeApp {
            checkedAmount = $0
            return true
        }

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertEqual(checkedAmount, 100)
        XCTAssertNotNil(app.scannedLightningInvoice)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertFalse(app.didRejectScannedPayment)
    }

    func testSparkSendReturnsBeforeCompletionSoCallersSeeTheCompletionEvent() {
        guard case let .bolt11Invoice(_, completionTimeoutSecs) = SparkManager.bolt11SendOptions else {
            return XCTFail("Expected bolt11 send options")
        }
        XCTAssertNil(completionTimeoutSecs)
    }

    func testExpiredInvoiceRefusalUsesTheScannerExpiryCopy() {
        let refusal = SparkManager.expiredInvoiceRefusal(SdkError.InvalidInput("Invoice has expired"))
        XCTAssertEqual(refusal?.errorDescription, t("other__scan__error__expired"))
        XCTAssertNil(SparkManager.expiredInvoiceRefusal(SdkError.InvalidInput("Invalid amount")))
        XCTAssertNil(SparkManager.expiredInvoiceRefusal(SdkError.Generic("Invoice has expired")))
    }

    func testLightningInvoiceSparkCannotPayIsRejected() async throws {
        let app = makeApp { _ in false }

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertTrue(app.didRejectScannedPayment)
    }

    func testAUnifiedInvoiceNothingOnSpendingCanPayOpensSavings() async throws {
        let app = makeUnifiedApp { _ in false }

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain, "Spending was picked with nothing to pay from")
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertNotNil(app.scannedOnchainInvoice)
    }

    func testAUnifiedInvoiceSparkCanPayOpensSpending() async throws {
        let app = makeUnifiedApp { _ in true }

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertNotNil(app.scannedLightningInvoice)
    }

    func testAScanOfTheWalletsOwnInvoiceIsRefused() async throws {
        let app = makeApp(isOwnInvoice: true) { _ in true }

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertTrue(app.didRejectScannedPayment)
        XCTAssertNil(app.scannedLightningInvoice)
    }

    func testAUnifiedCodeWithTheWalletsOwnInvoiceOpensSavings() async throws {
        let app = makeUnifiedApp(isOwnInvoice: true) { _ in true }

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
    }

    func testManualEntryRefusesTheWalletsOwnInvoice() async {
        for (isOwnInvoice, expected) in [(true, .ownInvoice), (false, .valid)] as [(Bool, ManualEntryValidationResult)] {
            let app = makeApp(isOwnInvoice: isOwnInvoice) { _ in true }
            let validated = expectation(description: "validated")
            let observation = app.$manualEntryValidationResult.dropFirst().sink {
                if $0 == expected {
                    validated.fulfill()
                }
            }

            app.validateManualEntryInput("lnbcrt1sparkonly", savingsBalanceSats: 0, spendingBalanceSats: 1000)

            await fulfillment(of: [validated], timeout: 5)
            observation.cancel()
            XCTAssertEqual(app.isManualEntryInputValid, !isOwnInvoice)
        }
    }

    func testOnlyASparkHintNamingTheWalletMakesAnInvoiceItsOwn() {
        func invoice(channel: String, node: String) -> Bolt11InvoiceDetails {
            Bolt11InvoiceDetails(
                amountMsat: nil, description: nil, descriptionHash: nil, expiry: 3600,
                invoice: BreezSdkSpark.Bolt11Invoice(bolt11: "lnbcrt1", source: PaymentRequestSource(bip21Uri: nil, bip353Address: nil)),
                minFinalCltvExpiryDelta: 18, network: .regtest, payeePubkey: "payee", paymentHash: "hash", paymentSecret: "secret",
                routingHints: [Bolt11RouteHint(hops: [Bolt11RouteHintHop(
                    srcNodeId: node, shortChannelId: channel, feesBaseMsat: 0, feesProportionalMillionths: 0, cltvExpiryDelta: 0,
                    htlcMinimumMsat: nil, htlcMaximumMsat: nil
                )])],
                timestamp: 1
            )
        }
        let spark = SparkManager.sparkAddressHintChannelId
        XCTAssertTrue(SparkManager.namesSparkIdentity(invoice(channel: spark, node: "02AB"), identityPubkey: "02ab"))
        XCTAssertFalse(SparkManager.namesSparkIdentity(invoice(channel: spark, node: "02cd"), identityPubkey: "02ab"))
        XCTAssertFalse(SparkManager.namesSparkIdentity(invoice(channel: "1x1x1", node: "02ab"), identityPubkey: "02ab"))
        XCTAssertTrue(SparkManager.hasRouteHints(invoice(channel: "1x1x1", node: "02ab")), "any channel leads to the payee")
        var hintless = invoice(channel: "1x1x1", node: "02ab")
        hintless.routingHints = [Bolt11RouteHint(hops: [])]
        XCTAssertFalse(SparkManager.hasRouteHints(hintless))
        hintless.routingHints = []
        XCTAssertFalse(SparkManager.hasRouteHints(hintless))
    }

    /// A deposit made while the app was closed is missing until the first sync, with or without a Lightning part.
    func testSavingsThatDoNotCoverAScanAreReadAgainAfterTheSync() async throws {
        for (lightning, synced, opens) in [(nil, 60000, true), ("lnbcrt1sparkonly", 60000, true), (nil, 1000, false)] as [(String?, UInt64, Bool)] {
            let app = makeOnchainApp(lightning: lightning)
            var asked: [UInt64] = []
            app.savingsAtLeast = {
                asked.append($0)
                return synced
            }

            try await app.handleScannedData(Self.fixedOnchainUri)

            XCTAssertEqual(asked, [50000])
            XCTAssertEqual(app.didRejectScannedPayment, !opens)
            XCTAssertEqual(app.scannedOnchainInvoice != nil, opens)
            XCTAssertNil(app.scannedLightningInvoice)
        }
    }

    func testAnInvoiceAReadySparkCannotPayIsRefused() async throws {
        let app = makeSparkApp(awaitsSpark: false)

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertTrue(app.didRejectScannedPayment, "Waited though Spark is ready")
        XCTAssertNil(app.scannedLightningInvoice)
    }

    func testAnInvoiceIsKeptWhileSparkConnects() async throws {
        let app = makeSparkApp(awaitsSpark: true)

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertFalse(app.didRejectScannedPayment)
        XCTAssertNotNil(app.scannedLightningInvoice)
    }

    func testAUnifiedInvoiceAReadySparkCannotPayOpensSavings() async throws {
        let app = makeSparkApp(awaitsSpark: false, savingsSats: 50000)

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertFalse(app.didRejectScannedPayment)
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
    }

    func testARescanOfATrackedQuickpayIsNotRefused() async throws {
        let app = makeSparkApp(awaitsSpark: false, hasOpenQuickPay: true)

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertFalse(app.didRejectScannedPayment, "Refused a payment QuickPay is still tracking")
        XCTAssertNotNil(app.scannedLightningInvoice)
    }

    func testAUnifiedRescanOfATrackedQuickpayKeepsItsLightningLeg() async throws {
        let app = makeSparkApp(awaitsSpark: false, hasOpenQuickPay: true)

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertNotNil(app.scannedLightningInvoice, "Switched a tracked QuickPay to Savings")
    }

    func testAUnifiedRescanOfATrackedQuickpayNeverOffersSavings() async throws {
        // Spending no longer covers the amount its own payment holds, and Savings does
        let app = makeTrackedQuickpayApp(isExpired: false)

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertFalse(app.didRejectScannedPayment)
        XCTAssertNotNil(app.scannedLightningInvoice)
        XCTAssertNil(app.scannedOnchainInvoice, "Offered Savings for a code QuickPay is still paying")
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    func testARescanOfATrackedQuickpayReplaysItAfterItsInvoiceExpires() async throws {
        for uri in [Self.unifiedUri, "lnbcrt1sparkonly"] {
            let app = makeTrackedQuickpayApp(isExpired: true)

            try await app.handleScannedData(uri)

            XCTAssertNotNil(app.scannedLightningInvoice, "\(uri) did not replay a payment in flight")
            XCTAssertNil(app.scannedOnchainInvoice, "\(uri) fell back to Savings")
        }
    }

    func testAnExpiredTrackedQuickpayThatCannotReplayIsRefusedNotSentFromSavings() async throws {
        for uri in [Self.unifiedUri, "lnbcrt1sparkonly"] {
            let app = makeTrackedQuickpayApp(isExpired: true)
            app.suppressQuickPay(UUID())

            try await app.handleScannedData(uri)

            XCTAssertNil(app.scannedLightningInvoice, "\(uri) opened an expired invoice for review")
            XCTAssertNil(app.scannedOnchainInvoice, "\(uri) fell back to Savings")
        }
    }

    /// Spark still connects, or is ready but holds less than the 100-sat invoice.
    private func makeSparkApp(awaitsSpark: Bool, savingsSats: UInt64 = 0, hasOpenQuickPay: Bool = false) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        awaitsSpark: awaitsSpark,
                        spendableOnchainBalanceSats: savingsSats,
                        totalLightningBalanceSats: 50
                    )
                },
                canSendLightning: { _ in false },
                decodeInvoice: { uri in
                    uri.hasPrefix("bitcoin:")
                        ? .onChain(invoice: OnChainInvoice(
                            address: "bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3", amountSatoshis: 0, label: nil, message: nil,
                            params: ["lightning": "lnbcrt1sparkonly"]
                        ))
                        : .lightning(invoice: self.invoice)
                },
                hasOpenQuickPay: { _ in hasOpenQuickPay }
            )
        )
    }

    /// Savings and nothing left on Spending, rescanning a code QuickPay is still paying.
    private func makeTrackedQuickpayApp(isExpired: Bool) -> AppViewModel {
        let invoice = LightningInvoice(
            bolt11: "lnbcrt1sparkonly",
            paymentHash: Data(),
            amountSatoshis: 100,
            timestampSeconds: UInt64(Date().timeIntervalSince1970),
            expirySeconds: 3600,
            isExpired: isExpired,
            description: nil,
            networkType: .regtest,
            payeeNodeId: nil
        )
        return AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        spendableOnchainBalanceSats: 50000,
                        totalLightningBalanceSats: 0
                    )
                },
                canSendLightning: { _ in false },
                decodeInvoice: { uri in
                    uri.hasPrefix("bitcoin:")
                        ? .onChain(invoice: OnChainInvoice(
                            address: "bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3", amountSatoshis: 0, label: nil, message: nil,
                            params: ["lightning": "lnbcrt1sparkonly"]
                        ))
                        : .lightning(invoice: invoice)
                },
                hasOpenQuickPay: { _ in true }
            )
        )
    }

    private static let fixedOnchainUri = "bitcoin:bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3"

    /// 1,000 sats of Savings and nothing on Spending, asked for 50,000 sats on-chain.
    private func makeOnchainApp(lightning: String?) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        spendableOnchainBalanceSats: 1000,
                        totalLightningBalanceSats: 0
                    )
                },
                canSendLightning: { _ in false },
                decodeInvoice: { uri in
                    uri.hasPrefix("bitcoin:")
                        ? .onChain(invoice: OnChainInvoice(
                            address: "bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3", amountSatoshis: 50000, label: nil, message: nil,
                            params: lightning.map { ["lightning": $0] }
                        ))
                        : .lightning(invoice: self.invoice)
                }
            ),
            onchainReadiness: Self.readySavings()
        )
    }

    private static func readySavings() -> OnchainReadinessSource {
        let source = OnchainReadinessSource()
        source.current = .ready
        return source
    }

    private static let unifiedUri = "bitcoin:bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3?lightning=lnbcrt1sparkonly"

    private func makeUnifiedApp(isOwnInvoice: Bool = false, canSendLightning: @escaping (UInt64) -> Bool) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        spendableOnchainBalanceSats: 50000,
                        totalLightningBalanceSats: 0
                    )
                },
                canSendLightning: canSendLightning,
                decodeInvoice: { uri in
                    uri.hasPrefix("bitcoin:")
                        ? .onChain(invoice: OnChainInvoice(
                            address: "bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3", amountSatoshis: 0, label: nil, message: nil,
                            params: ["lightning": "lnbcrt1sparkonly"]
                        ))
                        : .lightning(invoice: self.invoice)
                },
                isOwnInvoice: { _ in isOwnInvoice }
            )
        )
    }

    private func makeApp(isOwnInvoice: Bool = false, canSendLightning: @escaping (UInt64) -> Bool) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        spendableOnchainBalanceSats: 0,
                        totalLightningBalanceSats: 9572
                    )
                },
                canSendLightning: canSendLightning,
                decodeInvoice: { _ in .lightning(invoice: self.invoice) },
                isOwnInvoice: { _ in isOwnInvoice }
            )
        )
    }

    private var invoice: LightningInvoice {
        LightningInvoice(
            bolt11: "lnbcrt1sparkonly",
            paymentHash: Data(),
            amountSatoshis: 100,
            timestampSeconds: UInt64(Date().timeIntervalSince1970),
            expirySeconds: 3600,
            isExpired: false,
            description: nil,
            networkType: .regtest,
            payeeNodeId: nil
        )
    }
}
