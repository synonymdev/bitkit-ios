@testable import Bitkit
import BitkitCore
import BreezSdkSpark
import XCTest

@MainActor
final class SparkLightningSendTests: XCTestCase {
    func testLightningInvoiceWithoutChannelsOpensPaymentWhenSparkCanPay() async throws {
        var checkedAmount: UInt64?
        let app = makeApp(hasChannelFreeRail: true) {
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

    func testLightningInvoiceWithoutChannelsOrSparkIsRejected() async throws {
        let app = makeApp(hasChannelFreeRail: false) { _ in false }

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertTrue(app.didRejectScannedPayment)
    }

    func testAUnifiedInvoiceNothingOnSpendingCanPayOpensSavings() async throws {
        // A channel whose peer is offline, with nothing to send even once it is back, and no Spark balance.
        let app = makeUnifiedApp(channelOutboundSats: 0) { _ in false }

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain, "Spending was picked with nothing to pay from")
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertNotNil(app.scannedOnchainInvoice)
    }

    func testAUnifiedInvoiceSparkCanPayOpensSpending() async throws {
        let app = makeUnifiedApp(channelOutboundSats: 0) { _ in true }

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertNotNil(app.scannedLightningInvoice)
    }

    func testAUnifiedInvoiceAChannelWithAnOfflinePeerCouldPayStillOpensSpending() async throws {
        let app = makeUnifiedApp(channelOutboundSats: 5000) { _ in false }

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    func testAnInvoiceAConnectingChannelCouldPayOpensThoughSparkCannotPayIt() async throws {
        let app = makeUnifiedApp(channelOutboundSats: 5000) { _ in false }

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertFalse(app.didRejectScannedPayment, "Refused before the channel connected")
        XCTAssertNotNil(app.scannedLightningInvoice)
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    func testAnInvoiceNoChannelCouldPayIsStillRefused() async throws {
        // A channel can't send the whole of what it has, as the fee comes on top.
        let connecting = makeUnifiedApp(channelOutboundSats: 100) { _ in false }
        let usable = makeUnifiedApp(hasUsableChannels: true, channelOutboundSats: 5000) { _ in false }

        for app in [connecting, usable] {
            try await app.handleScannedData("lnbcrt1sparkonly")

            XCTAssertTrue(app.didRejectScannedPayment)
            XCTAssertNil(app.scannedLightningInvoice)
        }
    }

    func testAnUnsyncedSavingsRefusalWaitsForTheFirstSync() async throws {
        // The node runs but its on-chain wallet has not synced, so a deposit made while the app was closed is missing.
        let app = makeOnchainApp(lightning: nil)

        try await app.handleScannedData(Self.fixedOnchainUri, hasSyncedSavings: false)

        XCTAssertFalse(app.didRejectScannedPayment, "Stale Savings refused the request before the first sync")
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
    }

    func testASyncedSavingsRefusalStillRefusesOnScan() async throws {
        let app = makeOnchainApp(lightning: nil)

        try await app.handleScannedData(Self.fixedOnchainUri)

        XCTAssertTrue(app.didRejectScannedPayment)
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testAnUnsyncedSavingsFallbackFromLightningWaitsForTheFirstSync() async throws {
        let app = makeOnchainApp(lightning: "lnbcrt1sparkonly")

        try await app.handleScannedData(Self.fixedOnchainUri, hasSyncedSavings: false)

        XCTAssertFalse(app.didRejectScannedPayment, "Stale Savings refused the on-chain fallback before the first sync")
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
    }

    func testAnInvoiceSparkCannotPayIsRefusedBeforeTheNodeStartsWithoutChannels() async throws {
        let app = makeNodeDownApp(hasKnownChannels: false)

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertTrue(app.didRejectScannedPayment, "Waited for a node that cannot pay without channels")
        XCTAssertNil(app.scannedLightningInvoice)
    }

    func testAnInvoiceSparkCannotPayWaitsForTheNodeWhenChannelsAreKnown() async throws {
        let app = makeNodeDownApp(hasKnownChannels: true)

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertFalse(app.didRejectScannedPayment)
        XCTAssertNotNil(app.scannedLightningInvoice)
    }

    func testAUnifiedInvoiceSparkCannotPayOpensSavingsBeforeTheNodeStartsWithoutChannels() async throws {
        let app = makeNodeDownApp(hasKnownChannels: false)

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertFalse(app.didRejectScannedPayment)
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
    }

    func testARescanOfATrackedQuickpayIsNotRefusedBeforeTheNodeStarts() async throws {
        let app = makeNodeDownApp(hasKnownChannels: false, hasOpenQuickPay: true)

        try await app.handleScannedData("lnbcrt1sparkonly")

        XCTAssertFalse(app.didRejectScannedPayment, "Refused a payment QuickPay is still tracking")
        XCTAssertNotNil(app.scannedLightningInvoice)
    }

    func testAUnifiedRescanOfATrackedQuickpayKeepsItsLightningLeg() async throws {
        let app = makeNodeDownApp(hasKnownChannels: false, hasOpenQuickPay: true)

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

    func testChannelsAreUnknownUntilTheNodeFirstPublishesThem() {
        XCTAssertTrue(ScanPaymentState.mayHaveChannels(publishedChannels: nil, storedChannelCount: nil), "Fresh install or restore")
        XCTAssertFalse(ScanPaymentState.mayHaveChannels(publishedChannels: nil, storedChannelCount: 0))
        XCTAssertTrue(ScanPaymentState.mayHaveChannels(publishedChannels: nil, storedChannelCount: 2))
        XCTAssertFalse(ScanPaymentState.mayHaveChannels(publishedChannels: [], storedChannelCount: 0))
    }

    /// The node has not started; Spark is ready but holds less than the 100-sat invoice.
    private func makeNodeDownApp(hasKnownChannels: Bool, hasOpenQuickPay: Bool = false) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: false,
                        spendableOnchainBalanceSats: 0,
                        totalLightningBalanceSats: 50,
                        hasChannels: false,
                        hasUsableChannels: false,
                        hasChannelFreeRail: true,
                        hasKnownChannels: hasKnownChannels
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

    /// A running node with Savings and no Lightning capacity left, rescanning a code QuickPay is still paying.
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
                        isNodeRunning: true,
                        spendableOnchainBalanceSats: 50000,
                        totalLightningBalanceSats: 0,
                        hasChannels: true,
                        hasUsableChannels: true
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

    /// A running node holding 1,000 sats of Savings, no channels and no Spark, asked for 50,000 sats on-chain.
    private func makeOnchainApp(lightning: String?) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: true,
                        spendableOnchainBalanceSats: 1000,
                        totalLightningBalanceSats: 0,
                        hasChannels: false,
                        hasUsableChannels: false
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
            )
        )
    }

    private static let unifiedUri = "bitcoin:bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3?lightning=lnbcrt1sparkonly"

    private func makeUnifiedApp(
        hasUsableChannels: Bool = false, channelOutboundSats: UInt64, canSendLightning: @escaping (UInt64) -> Bool
    ) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: true,
                        spendableOnchainBalanceSats: 50000,
                        totalLightningBalanceSats: 0,
                        hasChannels: true,
                        hasUsableChannels: hasUsableChannels,
                        hasChannelFreeRail: true,
                        channelOutboundSats: channelOutboundSats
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
                }
            )
        )
    }

    private func makeApp(hasChannelFreeRail: Bool, canSendLightning: @escaping (UInt64) -> Bool) -> AppViewModel {
        AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: true,
                        spendableOnchainBalanceSats: 0,
                        totalLightningBalanceSats: 9572,
                        hasChannels: false,
                        hasUsableChannels: false,
                        hasChannelFreeRail: hasChannelFreeRail
                    )
                },
                canSendLightning: canSendLightning,
                decodeInvoice: { _ in .lightning(invoice: self.invoice) }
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
