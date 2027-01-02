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
        let app = makeRescanApp(isExpired: false, hasOpenQuickPay: { true })

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertFalse(app.didRejectScannedPayment)
        XCTAssertNotNil(app.scannedLightningInvoice)
        XCTAssertNil(app.scannedOnchainInvoice, "Offered Savings for a code QuickPay is still paying")
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    func testARescanOfATrackedQuickpayReplaysItAfterItsInvoiceExpires() async throws {
        for uri in [Self.unifiedUri, "lnbcrt1sparkonly"] {
            let app = makeRescanApp(isExpired: true, hasOpenQuickPay: { true })

            try await app.handleScannedData(uri)

            XCTAssertNotNil(app.scannedLightningInvoice, "\(uri) did not replay a payment in flight")
            XCTAssertNil(app.scannedOnchainInvoice, "\(uri) fell back to Savings")
        }
    }

    func testAnExpiredTrackedQuickpayThatCannotReplayIsRefusedNotSentFromSavings() async throws {
        for uri in [Self.unifiedUri, "lnbcrt1sparkonly"] {
            let app = makeRescanApp(isExpired: true, hasOpenQuickPay: { true })
            app.suppressQuickPay(UUID())

            try await app.handleScannedData(uri)

            XCTAssertNil(app.scannedLightningInvoice, "\(uri) opened an expired invoice for review")
            XCTAssertNil(app.scannedOnchainInvoice, "\(uri) fell back to Savings")
        }
    }

    /// Its swipe shows the earlier payment. While it can't be told, Savings is still offered, which asks again.
    func testACodeWhoseInvoiceMayHaveBeenSentIsReviewedOverLightning() async throws {
        let cases: [(String, Bool, (Bool?) -> AppViewModel)] = [
            ("expired", false, { wasSent in self.makeRescanApp(isExpired: true, wasSent: { wasSent }) }),
            ("expired since it was read", false, { wasSent in
                self.makeRescanApp(isExpired: false, expirySeconds: 0, canSendLightning: true, wasSent: { wasSent })
            }),
            ("too little to send", false, { wasSent in self.makeRescanApp(isExpired: false, wasSent: { wasSent }) }),
            ("the node is off", false, { wasSent in self.makeRescanApp(isExpired: false, isNodeRunning: false, wasSent: { wasSent }) }),
            ("Spending covers it", true, { wasSent in self.makeRescanApp(isExpired: false, canSendLightning: true, wasSent: { wasSent }) }),
        ]
        for (name, isPayable, makeApp) in cases {
            let sent = makeApp(true)
            try await sent.handleScannedData(Self.unifiedUri)

            XCTAssertNotNil(sent.scannedLightningInvoice, name)
            XCTAssertNil(sent.scannedOnchainInvoice, name)
            XCTAssertEqual(sent.selectedWalletToPayFrom, .lightning, name)
            XCTAssertEqual(sent.wasSentBefore, true, name)
            XCTAssertFalse(sent.didRejectScannedPayment, name)

            let unknown = makeApp(nil)
            try await unknown.handleScannedData(Self.unifiedUri)

            XCTAssertNotNil(unknown.scannedLightningInvoice, name)
            XCTAssertNotNil(unknown.scannedOnchainInvoice, name)
            XCTAssertEqual(unknown.selectedWalletToPayFrom, .lightning, name)
            XCTAssertNil(unknown.wasSentBefore, name)

            let unsent = makeApp(false)
            try await unsent.handleScannedData(Self.unifiedUri)

            XCTAssertEqual(unsent.scannedLightningInvoice != nil, isPayable, name)
            XCTAssertNotNil(unsent.scannedOnchainInvoice, name)
            XCTAssertEqual(unsent.wasSentBefore, false, name)
        }
    }

    /// The fees on offer are for that amount, too. A code whose address names none keeps the amount on review.
    func testACodeMovedToSavingsPaysWhatItsAddressAsksFor() async throws {
        for (onchainSats, expected) in [(2000, 2000), (0, 100)] as [(UInt64, UInt64)] {
            let app = makeRescanApp(isExpired: false, onchainSats: onchainSats, canSendLightning: true)
            try await app.handleScannedData(Self.unifiedUri)
            let wallet = WalletViewModel()
            wallet.sendAmountSats = 100

            XCTAssertEqual(app.onchainAmountSats(wallet.sendAmountSats), expected)
            app.payOnchain(from: wallet)

            XCTAssertEqual(wallet.sendAmountSats, expected)
            XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
            XCTAssertNotNil(app.scannedLightningInvoice, "Spending stays on offer")

            wallet.sendAmountSats = 1500
            app.payOnchain(from: wallet)
            XCTAssertEqual(wallet.sendAmountSats, 1500, "Savings and a hardware wallet pay the same amount")
        }
    }

    /// The invoice stayed only while it couldn't be told whether it was sent.
    func testACodeMovedToSavingsLosesAnExpiredInvoice() async throws {
        for (name, isExpired, expirySeconds) in [("when scanned", true, 3600), ("since", false, 0)] as [(String, Bool, UInt64)] {
            var wasSent: Bool?
            let app = makeRescanApp(isExpired: isExpired, expirySeconds: expirySeconds, canSendLightning: true, wasSent: { wasSent })
            try await app.handleScannedData(Self.unifiedUri)
            XCTAssertNotNil(app.scannedLightningInvoice, name)

            wasSent = false
            app.leaveLightning { app.payOnchain(from: WalletViewModel()) }
            await eventually { app.selectedWalletToPayFrom == .onchain }

            XCTAssertNil(app.scannedLightningInvoice, name)
            XCTAssertNotNil(app.scannedOnchainInvoice, name)
        }
    }

    /// What the review asks before it switches to Savings or a hardware wallet, or lists the speeds, which pay from Savings.
    func testACodeLeavesLightningOnlyWhereItsInvoiceWasNeverSent() async throws {
        var (wasSent, isQuickPayOpen): (Bool?, Bool) = (false, false)
        var whileAsking: () -> Void = {}
        func scannedApp() async throws -> AppViewModel {
            (wasSent, isQuickPayOpen, whileAsking) = (false, false, {})
            let app = makeRescanApp(isExpired: false, canSendLightning: true, hasOpenQuickPay: { isQuickPayOpen }, wasSent: {
                whileAsking()
                return wasSent
            })
            try await app.handleScannedData(Self.unifiedUri)
            XCTAssertNotNil(app.scannedLightningInvoice)
            XCTAssertNotNil(app.scannedOnchainInvoice)
            return app
        }
        var left = 0

        let unsent = try await scannedApp()
        unsent.leaveLightning { left += 1 }
        await eventually { left == 1 }
        XCTAssertNotNil(unsent.scannedOnchainInvoice)
        unsent.selectedWalletToPayFrom = .onchain
        unsent.leaveLightning { left += 1 }
        XCTAssertEqual(left, 2, "Savings has nothing to ask")

        for sentByQuickPay in [false, true] {
            let sent = try await scannedApp()
            (wasSent, isQuickPayOpen) = (!sentByQuickPay, sentByQuickPay)
            sent.leaveLightning { left += 1 }
            await eventually { sent.wasSentBefore == true }
            XCTAssertNil(sent.scannedOnchainInvoice)
            XCTAssertEqual(sent.selectedWalletToPayFrom, .lightning)
            sent.resetSendState()
            XCTAssertEqual(sent.wasSentBefore, false, "The next payment's own")
        }

        let unknown = try await scannedApp()
        wasSent = nil
        unknown.leaveLightning { left += 1 }
        await eventually { unknown.wasSentBefore == nil }
        XCTAssertNotNil(unknown.scannedOnchainInvoice, "Savings stays on offer")
        XCTAssertEqual(left, 2)
        wasSent = false
        unknown.leaveLightning { left += 1 }
        await eventually { left == 3 }

        let replaced = try await scannedApp()
        whileAsking = { replaced.resetSendState() }
        let stays = await replaced.staysOnLightning()
        XCTAssertTrue(stays, "Another payment took over")
        XCTAssertEqual(replaced.wasSentBefore, false)
        XCTAssertEqual(left, 3)
    }

    /// The swipe pays what it showed, so the answer a tap waits for comes too late for it, also once the swipe has ended.
    func testASwipeAndALaterTapGoBeforeATapThatWaits() async throws {
        var asked = 0
        var isAnswered = true
        var taps: [String] = []
        let app = makeRescanApp(isExpired: false, canSendLightning: true, wasSentLimit: .seconds(60), wasSent: {
            asked += 1
            await self.eventually { isAnswered }
            return false
        })
        try await app.handleScannedData(Self.unifiedUri)
        (asked, isAnswered) = (0, false)

        app.leaveLightning { taps.append("before the swipe") }
        await eventually { asked == 1 }
        app.stopLeavingLightning()
        app.leaveLightning { taps.append("source") }
        app.leaveLightning { taps.append("fee") }
        await eventually { asked == 3 }
        XCTAssertEqual(taps, [])
        isAnswered = true
        await eventually { !taps.isEmpty }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(taps, ["fee"])
    }

    /// The swipe stops where what it pays has changed, and it looks for an earlier send itself. Spending picked again on Amount
    /// stays, also where the answer would let the code go to Savings.
    func testAnAnswerAfterASwipeOrSpendingPickedAgainLeavesTheSendAsItWas() async throws {
        for (wasSent, picksAgain) in [(true, false), (nil, false), (true, true), (nil, true), (false, true)] as [(Bool?, Bool)] {
            let name = "\(String(describing: wasSent)), picked again: \(picksAgain)"
            var (answer, isAnswered, answers): (Bool?, Bool, Int) = (false, true, 0)
            var hasLeft = false
            let app = makeRescanApp(isExpired: false, canSendLightning: true, wasSentLimit: .seconds(60), wasSent: {
                await self.eventually { isAnswered }
                answers += 1
                return answer
            })
            try await app.handleScannedData(Self.unifiedUri)
            (answer, isAnswered) = (wasSent, false)

            if picksAgain {
                SendAmountView.pick(.savings, over: .spending, app: app) { hasLeft = true }
                SendAmountView.pick(.spending, over: .spending, app: app) { XCTFail("Spending already pays") }
            } else {
                app.leaveLightning { hasLeft = true }
                app.stopLeavingLightning()
            }
            isAnswered = true
            await eventually { answers == 2 }
            try await Task.sleep(for: .milliseconds(100))

            XCTAssertNotNil(app.scannedOnchainInvoice, name)
            XCTAssertEqual(app.wasSentBefore, false, name)
            XCTAssertFalse(hasLeft, name)
        }
    }

    func testACodeStaysOnLightningWhenTheAnswerTakesTooLong() async throws {
        let app = makeRescanApp(isExpired: false, wasSentLimit: .milliseconds(50), wasSent: {
            try? await Task.sleep(for: .seconds(4))
            return false
        })

        try await app.handleScannedData(Self.unifiedUri)

        XCTAssertNotNil(app.scannedLightningInvoice)
        XCTAssertNil(app.wasSentBefore, "It can't be told")
        let stays = await app.staysOnLightning()
        XCTAssertTrue(stays)
        XCTAssertNotNil(app.scannedOnchainInvoice)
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

    /// A node with Savings and no Lightning capacity left, or while it is off Spark with none, rescanning a code.
    private func makeRescanApp(
        isExpired: Bool, expirySeconds: UInt64 = 3600, onchainSats: UInt64 = 0, isNodeRunning: Bool = true, canSendLightning: Bool = false,
        hasOpenQuickPay: @escaping () -> Bool = { false },
        wasSentLimit: Duration = .seconds(3), wasSent: @escaping @MainActor () async -> Bool? = { false }
    ) -> AppViewModel {
        let invoice = LightningInvoice(
            bolt11: "lnbcrt1sparkonly",
            paymentHash: Data(),
            amountSatoshis: 100,
            timestampSeconds: UInt64(Date().timeIntervalSince1970),
            expirySeconds: expirySeconds,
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
                        isNodeRunning: isNodeRunning,
                        spendableOnchainBalanceSats: 50000,
                        totalLightningBalanceSats: 0,
                        hasChannels: isNodeRunning,
                        hasUsableChannels: isNodeRunning,
                        hasChannelFreeRail: !isNodeRunning,
                        hasKnownChannels: isNodeRunning
                    )
                },
                canSendLightning: { _ in canSendLightning },
                decodeInvoice: { uri in
                    uri.hasPrefix("bitcoin:")
                        ? .onChain(invoice: OnChainInvoice(
                            address: "bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3", amountSatoshis: onchainSats, label: nil, message: nil,
                            params: ["lightning": "lnbcrt1sparkonly"]
                        ))
                        : .lightning(invoice: invoice)
                },
                hasOpenQuickPay: { _ in hasOpenQuickPay() },
                wasSent: { _, _ in await wasSent() },
                wasSentLimit: wasSentLimit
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
