@testable import Bitkit
import BitkitCore
import XCTest

@MainActor
final class ScannerManagerTests: XCTestCase {
    private let paymentURI = "bitcoin:bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
    private let authURIs = [
        "pubkyauth://signin",
        "PUBKYAUTH://signin_grant",
        "bitkit://pubky-auth/setup?caps=/pub/example/:rw",
        "pubkyring://signup",
    ]

    override func setUp() {
        super.setUp()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
    }

    func testSendScanRejectsPubkyAuthWithoutSuccessHaptic() async {
        var hapticCount = 0
        let scanner = ScannerManager { hapticCount += 1 }
        let app = configure(scanner)
        var completionCount = 0

        for uri in authURIs {
            XCTAssertTrue(PubkyAuthRequest.isProtocolURL(uri), uri)
            await scanner.handleSendScan(QRCodePayload(string: uri, data: nil)) { route in
                completionCount += 1
                XCTAssertNil(route)
            }
        }

        XCTAssertEqual(completionCount, authURIs.count)
        XCTAssertEqual(hapticCount, 0)
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testGenericSendScanRejectsPubkyAuthWithoutSuccessHaptic() async {
        var hapticCount = 0
        let scanner = ScannerManager { hapticCount += 1 }
        let app = configure(scanner)

        for uri in authURIs {
            XCTAssertTrue(PubkyAuthRequest.isProtocolURL(uri), uri)
            await scanner.handleScan(QRCodePayload(string: uri, data: nil), context: .send)
        }

        XCTAssertEqual(hapticCount, 0)
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testSendPaymentScanPlaysOneSuccessHapticAndReturnsAmountRoute() async {
        var hapticCount = 0
        let scanner = ScannerManager { hapticCount += 1 }
        let app = configure(scanner)
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        var completionCount = 0

        await scanner.handleSendScan(paymentURI) { route in
            completionCount += 1
            XCTAssertEqual(route, .amount)
        }

        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(hapticCount, 1)
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertEqual(app.sendStateOwnerID, sheets.activeSheetConfiguration?.presentationID)
    }

    func testGenericSendPaymentScanPlaysOneSuccessHaptic() async {
        var hapticCount = 0
        let scanner = ScannerManager { hapticCount += 1 }
        let app = configure(scanner)

        await scanner.handleScan(paymentURI, context: .send)

        XCTAssertEqual(hapticCount, 1)
        XCTAssertNotNil(app.scannedOnchainInvoice)
    }

    func testHardwareSendCameraAndNearbyExplainWhyLightningInvoiceIsRejected() async {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let toasts = ToastWindowManager.shared
        toasts.hideToast()
        defer { toasts.hideToast() }

        let uri = "lightning:\(PosNfcFixtures.squareInvoice)"
        var invoice = LightningInvoice(
            bolt11: PosNfcFixtures.squareInvoice, paymentHash: Data(repeating: 1, count: 32), amountSatoshis: 0,
            timestampSeconds: 0, expirySeconds: 0, isExpired: false, description: nil,
            networkType: .regtest, payeeNodeId: nil
        )
        let offerOnly = "bitcoin:?lno=\(invoice.bolt11)"
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(offerOnly))) {}
        let app = configure(scanner, decodeInvoice: { input in
            // bitkit-core decodes a `bitcoin:` URI without an address as its invoice.
            if input == invoice.bolt11 || input == "bitcoin:?lightning=\(invoice.bolt11)" {
                return .lightning(invoice: invoice)
            }
            return try await decode(invoice: input)
        })
        let payload = QRCodePayload(string: uri, data: nil)
        var routes: [SendRoute?] = []

        await scanner.handleSendScan(payload, scope: .onchainPayments) { routes.append($0) }
        XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, "HardwareOnchainOnlyToast")
        XCTAssertEqual(toasts.currentToast?.title, t("hardware__send_onchain_only_title"))
        XCTAssertEqual(toasts.currentToast?.description, t("hardware__send_onchain_only_text"))

        toasts.hideToast()
        let wrappedPayload = QRCodePayload(string: "bitcoin:?lightning=\(invoice.bolt11)", data: nil)
        await scanner.handleSendScan(wrappedPayload, scope: .onchainPayments) { XCTAssertNil($0) }
        XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, "HardwareOnchainOnlyToast")

        toasts.hideToast()
        let wasTaken = await scanner.handleSendNearbyRequest(uri, scope: .onchainPayments) { routes.append($0) }
        XCTAssertFalse(wasTaken)
        XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, "HardwareOnchainOnlyToast")
        XCTAssertEqual(routes, [nil, nil])
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertNil(app.scannedOnchainInvoice)

        toasts.hideToast()
        let tookOffer = await scanner.handleSendNearbyRequest(offerOnly, scope: .onchainPayments) { XCTAssertNil($0) }
        XCTAssertFalse(tookOffer)
        XCTAssertEqual(toasts.currentToast?.title, t("other__qr_error_header"))

        toasts.hideToast()
        await scanner.handleSendNfcRead(scope: .onchainPayments) { XCTAssertNil($0) }
        XCTAssertEqual(toasts.currentToast?.title, t("other__qr_error_header"))

        toasts.hideToast()
        await scanner.handleSendScan(payload) { routes.append($0) }
        XCTAssertEqual(routes, [nil, nil, .amount])
        XCTAssertNotNil(app.scannedLightningInvoice)
        XCTAssertNil(toasts.currentToast)

        let invalidInvoices: [(Bool, NetworkType, String, String)] = [
            (true, .regtest, "ExpiredLightningToast", "other__scan__error__expired"),
            (false, .bitcoin, "InvalidAddressToast", "other__scan__error__generic"),
            (true, .bitcoin, "InvalidAddressToast", "other__scan__error__generic"),
        ]
        for (isExpired, network, identifier, message) in invalidInvoices {
            invoice.isExpired = isExpired
            invoice.networkType = network

            toasts.hideToast()
            await scanner.handleSendScan(payload, scope: .onchainPayments) { XCTAssertNil($0) }
            XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, identifier)
            XCTAssertEqual(toasts.currentToast?.description, t(message))
            XCTAssertNil(app.scannedLightningInvoice)

            toasts.hideToast()
            let routedNearby = await scanner.handleSendNearbyRequest(uri, scope: .onchainPayments) { XCTAssertNil($0) }
            XCTAssertFalse(routedNearby)
            XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, identifier)
            XCTAssertEqual(toasts.currentToast?.description, t(message))
            XCTAssertNil(app.scannedLightningInvoice)

            toasts.hideToast()
            await scanner.handleSendScan(payload) { XCTAssertNil($0) }
            XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, identifier)
            XCTAssertNil(app.scannedLightningInvoice)
        }
    }

    func testSendScanDropsTheAmountEnteredForAnEarlierRecipient() async {
        snapshotAppDefaultsDomain()
        SettingsViewModel.shared.storeQuickpaySettings(enabled: false)
        let lnurl = "https://example.com/lnurlp/wallet"
        let wallet = WalletViewModel()
        let scanner = ScannerManager {}
        let request = imageTestLnurl(amount: 1_000_000)
        let app = configure(scanner, wallet: wallet, runningNodeBalanceSats: 100_000, decodeInvoice: { input in
            input == lnurl ? .lnurlPay(data: request) : try await decode(invoice: input)
        }, arrange: { $0 = ScanPaymentOperations(state: $0.state, canSendLightning: { $0 <= 100_000 }, decodeInvoice: $0.decodeInvoice) })
        let cases: [(uri: String, route: SendRoute, amount: UInt64?)] = [
            (lnurl, .lnurlPayConfirm, nil),
            ("\(paymentURI)?amount=0.0001", .confirm, 10000),
        ]
        for (uri, expectedRoute, expectedAmount) in cases {
            for isFundingSwitchDraft in [true, false] {
                wallet.sendAmountSats = 5000
                wallet.sendAmountDraftGeneration = isFundingSwitchDraft ? app.sendStateGeneration : nil
                wallet.isMaxAmountSend = true
                wallet.selectedUtxos = []
                var routes: [SendRoute?] = []
                await scanner.handleSendScan(uri) { routes.append($0) }
                XCTAssertEqual(routes, [expectedRoute])
                XCTAssertEqual(wallet.sendAmountSats, expectedAmount, "The earlier recipient's 5,000 sats must not be reviewed")
                XCTAssertNil(wallet.sendAmountDraftGeneration)
                XCTAssertFalse(wallet.isMaxAmountSend, "A fee change would raise the new amount to the maximum")
                XCTAssertNil(wallet.selectedUtxos)
            }
        }
    }

    func testHardwareSendCameraExplainsWhyLnurlPayIsRejected() async {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let toasts = ToastWindowManager.shared
        toasts.hideToast()
        defer { toasts.hideToast() }

        let scanner = ScannerManager {}
        let uri = "https://example.com/lnurlp/wallet"
        let request = LnurlPayData(
            uri: uri, callback: "https://example.com/callback", minSendable: 1000, maxSendable: 10000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        let app = configure(scanner, decodeInvoice: { _ in .lnurlPay(data: request) })
        let payload = QRCodePayload(string: uri, data: nil)

        await scanner.handleSendScan(payload, scope: .onchainPayments) { XCTAssertNil($0) }
        XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, "HardwareOnchainOnlyToast")
        XCTAssertNil(app.lnurlPayData)
    }

    func testHardwareSendManualEntryExplainsWhyLightningOnlyRequestsAreRejected() async {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let toasts = ToastWindowManager.shared
        defer { toasts.hideToast() }

        let bolt11 = PosNfcFixtures.squareInvoice
        let lnurl = "https://example.com/lnurlp/wallet"
        let scanner = ScannerManager {}
        let app = configure(scanner, decodeInvoice: { input in
            if input == lnurl {
                return .lnurlPay(data: LnurlPayData(
                    uri: lnurl, callback: "https://example.com/callback", minSendable: 1000, maxSendable: 10000,
                    metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
                ))
            }
            // bitkit-core decodes a `bitcoin:` URI without an address as its invoice.
            guard [bolt11, "bitcoin:?lightning=\(bolt11)", "expired-invoice", "wrong-network-invoice"].contains(input) else {
                throw DecodingError.InvalidFormat
            }
            return .lightning(invoice: LightningInvoice(
                bolt11: bolt11, paymentHash: Data(repeating: 1, count: 32), amountSatoshis: 1000,
                timestampSeconds: 0, expirySeconds: 0, isExpired: input == "expired-invoice", description: nil,
                networkType: input == "wrong-network-invoice" ? .bitcoin : .regtest, payeeNodeId: nil
            ))
        })

        let cases: [(String, ScanHandlingScope, Int, ManualEntryValidationResult, String?)] = [
            ("lightning:\(bolt11)", .onchainPayments, 0, .onchainOnly, "HardwareOnchainOnlyToast"),
            ("bitcoin:?lightning=\(bolt11)", .onchainPayments, 0, .onchainOnly, "HardwareOnchainOnlyToast"),
            (lnurl, .onchainPayments, 0, .onchainOnly, "HardwareOnchainOnlyToast"),
            (bolt11, .unrestricted, 1000, .valid, nil),
            ("expired-invoice", .onchainPayments, 0, .expiredLightningOnly, "ExpiredLightningToast"),
            ("wrong-network-invoice", .onchainPayments, 1000, .invalid, "InvalidAddressToast"),
            ("unreadable", .onchainPayments, 0, .invalid, "InvalidAddressToast"),
        ]
        for (input, scope, spendingBalance, expected, warning) in cases {
            toasts.hideToast()
            let validated = expectation(description: "Manual entry validated")
            let observation = app.$isManualEntryInputValid.dropFirst().sink { _ in validated.fulfill() }
            app.validateManualEntryInput(input, savingsBalanceSats: 100_000, spendingBalanceSats: spendingBalance, scope: scope)
            await fulfillment(of: [validated], timeout: 5)
            observation.cancel()
            XCTAssertEqual(app.manualEntryValidationResult, expected, input)
            XCTAssertEqual(app.isManualEntryInputValid, expected == .valid, input)
            XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, warning, input)
        }
    }

    func testClosedHardwareManualEntryDoesNotPresentALateValidationWarning() async {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let toasts = ToastWindowManager.shared
        toasts.hideToast()
        defer { toasts.hideToast() }

        let scanner = ScannerManager {}
        let started = expectation(description: "Manual invoice decoding started")
        let gate = AsyncGate()
        let bolt11 = PosNfcFixtures.squareInvoice
        let app = configure(scanner, decodeInvoice: { _ in
            started.fulfill()
            await gate.wait()
            return .lightning(invoice: LightningInvoice(
                bolt11: bolt11, paymentHash: Data(repeating: 1, count: 32), amountSatoshis: 1000,
                timestampSeconds: 0, expirySeconds: 0, isExpired: false, description: nil,
                networkType: .regtest, payeeNodeId: nil
            ))
        })
        let validated = expectation(description: "Closed manual entry published a result")
        validated.isInverted = true
        let observation = app.$manualEntryValidationResult.dropFirst().sink { _ in validated.fulfill() }

        app.validateManualEntryInput(bolt11, savingsBalanceSats: 100_000, spendingBalanceSats: 0, scope: .onchainPayments)
        await fulfillment(of: [started], timeout: 5)
        app.invalidateManualEntryValidation()
        gate.open()
        await fulfillment(of: [validated], timeout: 0.25)

        observation.cancel()
        XCTAssertNil(toasts.currentToast)
    }

    func testHardwareSendManualSubmitShowsTheHardwareWarningForARejectedLightningInvoice() async {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let toasts = ToastWindowManager.shared
        defer { toasts.hideToast() }

        let scanner = ScannerManager {}
        let bolt11 = PosNfcFixtures.squareInvoice
        let app = configure(scanner, decodeInvoice: { input in
            // bitkit-core decodes a `bitcoin:` URI without an address as its invoice.
            guard [bolt11, "bitcoin:?lightning=\(bolt11)"].contains(input) else { throw DecodingError.InvalidFormat }
            return .lightning(invoice: LightningInvoice(
                bolt11: bolt11, paymentHash: Data(repeating: 1, count: 32), amountSatoshis: 1000,
                timestampSeconds: 0, expirySeconds: 0, isExpired: false, description: nil,
                networkType: .regtest, payeeNodeId: nil
            ))
        })

        for input in [bolt11, "bitcoin:?lightning=\(bolt11)"] {
            toasts.hideToast()
            do {
                try await app.handleScannedData(input, scope: .onchainPayments)
                XCTFail("Expected Hardware Send to reject a Lightning invoice")
            } catch {
                app.toast(error)
            }
            XCTAssertEqual(toasts.currentToast?.accessibilityIdentifier, "HardwareOnchainOnlyToast", input)
            XCTAssertNil(app.scannedLightningInvoice)
        }
    }

    func testHardwareSendRefusesAnAddresslessLnurlWithoutDecodingIt() async {
        let scanner = ScannerManager {}
        let app = configure(scanner, decodeInvoice: { input in
            XCTFail("Decoded \(input)")
            throw DecodingError.InvalidFormat
        })

        do {
            try await app.handleScannedData("bitcoin:?lightning=lnurl1dp68gurn8ghj7", scope: .onchainPayments)
            XCTFail("Expected Hardware Send to refuse an LNURL")
        } catch {}
        XCTAssertNil(app.scannedLightningInvoice)
    }

    func testHardwareSendManualEntryDoesNotDecodeAnLnurl() async {
        let address = paymentURI.replacingOccurrences(of: "bitcoin:", with: "")
        let lnurl = "lnurl1dp68gurn8ghj7"
        let cases: [(String, ManualEntryValidationResult)] = [
            ("bitcoin:?lightning=\(lnurl)", .invalid),
            ("bitcoin:?bcrt=\(address)&lightning=\(lnurl)", .valid),
            ("\(paymentURI)?lightning=\(lnurl)", .valid),
        ]
        let scanner = ScannerManager {}
        let app = configure(scanner, decodeInvoice: { input in
            guard input != lnurl, cases.dropFirst().contains(where: { $0.0 == input }) else {
                XCTFail("Decoded \(input)")
                throw DecodingError.InvalidFormat
            }
            return try await decode(invoice: input)
        })
        for (input, expected) in cases {
            let validated = expectation(description: "Manual entry validated")
            let observation = app.$isManualEntryInputValid.dropFirst().sink { _ in validated.fulfill() }
            app.validateManualEntryInput(input, savingsBalanceSats: 100_000, spendingBalanceSats: 0, scope: .onchainPayments)
            await fulfillment(of: [validated], timeout: 5)
            observation.cancel()
            XCTAssertEqual(app.manualEntryValidationResult, expected, input)
        }
    }

    func testHardwareSendCameraKeepsOnchainAddressInUnifiedRequest() async {
        let scanner = ScannerManager {}
        let app = configure(scanner)
        let payload = QRCodePayload(string: paymentURI + "?lightning=" + PosNfcFixtures.squareInvoice, data: nil)
        var routes: [SendRoute?] = []

        await scanner.handleSendScan(payload, scope: .onchainPayments) { routes.append($0) }
        XCTAssertEqual(routes, [.amount])
        XCTAssertEqual(app.scannedOnchainInvoice?.address, paymentURI.replacingOccurrences(of: "bitcoin:", with: ""))
        XCTAssertNil(app.scannedLightningInvoice)
    }

    func testHardwareSendRefusesACodeWhoseInvoiceWasPaidOverLightning() async {
        let other = "bitcoin:bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3"
        let cases: [(name: String, isQuickPayOpen: Bool, earlier: EarlierLightningPayment?, refusal: EarlierLightningPayment?)] = [
            ("paid", false, .paid, .paid),
            ("pending", false, .pending, .pending),
            ("QuickPay still pays it", true, .unsent, .pending),
            ("never sent, or failed", false, .unsent, nil),
            ("it can't be told", false, nil, nil),
        ]
        for (name, isQuickPayOpen, earlier, refusal) in cases {
            let scanner = ScannerManager {}
            let app = configure(scanner, decodeInvoice: hardwareCodeDecoder(lightning: PosNfcFixtures.squareInvoice)) {
                $0.hasOpenQuickPay = { _ in isQuickPayOpen }
                $0.earlierPayment = { _, _ in earlier }
            }
            var routes: [SendRoute?] = []
            func scan(_ uri: String) async {
                await scanner.handleSendScan(uri, scope: .onchainPayments) { routes.append($0) }
            }

            await scan(hardwareCode)
            XCTAssertEqual(app.hardwareCodeRefusal?.earlier, refusal, name)
            XCTAssertEqual(routes, [refusal == nil ? SendRoute.amount : nil], name)
            XCTAssertEqual(app.hasSendPaymentTarget, refusal == nil, name)
            guard refusal != nil else { continue }

            // Its alert isn't on screen, as while another sheet closes, so the next codes are read
            await scan(hardwareCode)
            XCTAssertEqual(app.hardwareCodeRefusal?.earlier, refusal, "\(name): the same code again")
            XCTAssertFalse(app.hasSendPaymentTarget, name)

            await scan(other)
            XCTAssertNil(app.hardwareCodeRefusal, name)
            XCTAssertEqual(routes, [nil, nil, .amount], "\(name): another code")
        }
    }

    /// Only an invoice is asked about. Nothing else beside the address is looked up, as an LNURL would be over the network.
    func testHardwareSendPaysACodeWhoseInvoiceWasNeverPaidAsItAsks() async {
        let invoice = PosNfcFixtures.squareInvoice
        let cases: [(name: String, lightning: String?, network: NetworkType, isExpired: Bool, isAsked: Bool)] = [
            ("a plain address", nil, .regtest, false, false),
            ("an invoice", invoice, .regtest, false, true),
            ("an invoice with its scheme", "lightning:\(invoice)", .regtest, false, true),
            ("an invoice in a Bitkit link", "bitkit://\(invoice)", .regtest, false, true),
            ("an expired invoice", invoice, .regtest, true, true),
            ("an invoice of another network", invoice, .bitcoin, false, false),
            ("an LNURL", "lnurl1dp68gurn8ghj7", .regtest, false, false),
            ("an LNURL with its scheme", "lightning:lnurl1dp68gurn8ghj7", .regtest, false, false),
            ("a Lightning address", "user@example.com", .regtest, false, false),
        ]
        for (name, lightning, network, isExpired, isAsked) in cases {
            var (read, asked) = ([String](), [String]())
            let scanner = ScannerManager {}
            let wallet = WalletViewModel()
            let app = configure(
                scanner, wallet: wallet,
                decodeInvoice: hardwareCodeDecoder(lightning: lightning, sats: 10000, network: network, isExpired: isExpired) { read.append($0) }
            ) {
                $0.earlierPayment = { bolt11, _ in
                    asked.append(bolt11)
                    return .unsent
                }
            }
            var routes: [SendRoute?] = []

            await scanner.handleSendScan(hardwareCode, scope: .onchainPayments) { routes.append($0) }

            XCTAssertEqual(routes, [.confirm], name)
            XCTAssertNil(app.hardwareCodeRefusal, name)
            XCTAssertEqual(app.scannedOnchainInvoice?.address, paymentURI.replacingOccurrences(of: "bitcoin:", with: ""), name)
            XCTAssertNil(app.scannedLightningInvoice, name)
            XCTAssertEqual(wallet.sendAmountSats, 10000, name)
            XCTAssertEqual(asked, isAsked ? [invoice] : [], name)
            XCTAssertEqual(Array(read.dropFirst()), lightning?.hasSuffix(invoice) == true ? [invoice] : [], name)
        }
    }

    func testTheDeviceSignsForACodeUnlessItsInvoiceWasPaidMeanwhileOrItsSendClosed() async throws {
        let cases: [(name: String, earlier: EarlierLightningPayment?, isShown: Bool, signs: Bool, refusal: EarlierLightningPayment?)] = [
            ("paid", .paid, true, false, .paid),
            ("pending", .pending, true, false, .pending),
            ("never sent, or failed", .unsent, true, true, nil),
            ("it can't be told", nil, true, true, nil),
            ("paid, and Send closed", .paid, false, false, nil),
            ("never sent, and Send closed", .unsent, false, false, nil),
        ]
        for (name, answer, isShown, signs, refusal) in cases {
            var earlier: EarlierLightningPayment? = .unsent
            let scanner = ScannerManager {}
            let app = configure(scanner, decodeInvoice: hardwareCodeDecoder(lightning: PosNfcFixtures.squareInvoice)) {
                $0.earlierPayment = { _, _ in earlier }
            }
            await scanner.handleSendScan(hardwareCode, scope: .onchainPayments) { _ in }
            let invoice = try XCTUnwrap(app.hardwareCodeInvoice, name)
            let presentationID = UUID()
            earlier = answer

            var isSigned = true
            do {
                try await app.checkHardwareCode(invoice, in: presentationID, isShown: { isShown })
            } catch {
                XCTAssertTrue(error is CancellationError, name)
                isSigned = false
            }

            XCTAssertEqual(isSigned, signs, name)
            XCTAssertEqual(app.hardwareCodeRefusal?.earlier, refusal, name)
            XCTAssertEqual(app.hardwareCodeRefusal?.presentationID, refusal == nil ? nil : presentationID, name)
        }
    }

    func testHardwareSendPaysACodeWhoseLookGetsNoAnswerInTime() async throws {
        let scanner = ScannerManager {}
        let app = configure(scanner, decodeInvoice: hardwareCodeDecoder(lightning: PosNfcFixtures.squareInvoice)) {
            $0.wasSentLimit = .milliseconds(50)
            $0.earlierPayment = { _, _ in
                try? await Task.sleep(for: .seconds(60))
                return .paid
            }
        }
        var routes: [SendRoute?] = []

        await scanner.handleSendScan(hardwareCode, scope: .onchainPayments) { routes.append($0) }
        XCTAssertEqual(routes, [.amount])

        try await app.checkHardwareCode(XCTUnwrap(app.hardwareCodeInvoice), in: nil, isShown: { true })
        XCTAssertNil(app.hardwareCodeRefusal)
    }

    func testAHardwareSendCodeWhoseInvoiceCantBeReadDoesntReplaceTheNextOne() async throws {
        let next = "bcrt1q95ukqhq8q3ymg74zvzpy0n9f8ec6xq26as60u3"
        let decode = hardwareCodeDecoder(lightning: PosNfcFixtures.squareInvoice)
        var reading: CheckedContinuation<Void, Never>?
        let app = configure(ScannerManager {}, decodeInvoice: { input in
            guard input == PosNfcFixtures.squareInvoice else { return try await decode(input) }
            await withCheckedContinuation { reading = $0 }
            throw DecodingError.InvalidFormat
        })
        let code = hardwareCode
        let first = Task { try await app.handleScannedData(code, scope: .onchainPayments) }
        await eventually("the invoice of the first code is being read") { reading != nil }

        try await app.handleScannedData("bitcoin:\(next)", scope: .onchainPayments)
        XCTAssertEqual(app.scannedOnchainInvoice?.address, next)
        reading?.resume()
        await assertThrowsAsync { try await first.value }

        XCTAssertEqual(app.scannedOnchainInvoice?.address, next)
    }

    private var hardwareCode: String {
        "\(paymentURI)?lightning=\(PosNfcFixtures.squareInvoice)"
    }

    /// Reads `hardwareCode` with `lightning` beside its address, any other `bitcoin:` text as an address alone, and the rest as
    /// an invoice.
    private func hardwareCodeDecoder(
        lightning: String?, sats: UInt64 = 0, network: NetworkType = .regtest, isExpired: Bool = false,
        onRead: @escaping (String) -> Void = { _ in }
    ) -> (String) async throws -> BitkitCore.Scanner {
        let code = hardwareCode
        return { input in
            onRead(input)
            guard input.hasPrefix("bitcoin:") else {
                return .lightning(invoice: LightningInvoice(
                    bolt11: input, paymentHash: Data(repeating: 1, count: 32), amountSatoshis: 7990, timestampSeconds: 0,
                    expirySeconds: 3600, isExpired: isExpired, description: nil, networkType: network, payeeNodeId: nil
                ))
            }
            return .onChain(invoice: OnChainInvoice(
                address: String(input.dropFirst("bitcoin:".count).prefix(while: { $0 != "?" })), amountSatoshis: sats, label: nil, message: nil,
                params: input == code ? lightning.map { ["lightning": $0] } : nil
            ))
        }
    }

    func testHardwareSendCameraKeepsUnreadableQRCodeWarning() async {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let toasts = ToastWindowManager.shared
        toasts.hideToast()
        defer { toasts.hideToast() }

        let scanner = ScannerManager {}
        _ = configure(scanner)
        var routes: [SendRoute?] = []

        let unreadableInputs: [String?] = [
            nil,
            "not a payment request",
            "bitcoin:?lightning=\(paymentURI)",
            "bitcoin:?lightning=\(PosNfcFixtures.squareInvoice)&req-pop=callback",
            "bitcoin:?lno=\(PosNfcFixtures.squareInvoice)",
            "bitcoin:?lightning=&lno=\(PosNfcFixtures.squareInvoice)",
        ]
        for value in unreadableInputs {
            toasts.hideToast()
            await scanner.handleSendScan(QRCodePayload(string: value, data: nil), scope: .onchainPayments) {
                routes.append($0)
            }
            XCTAssertEqual(toasts.currentToast?.title, t("other__qr_error_header"))
            XCTAssertEqual(toasts.currentToast?.description, t("other__qr_error_text"))
        }
        XCTAssertEqual(routes, Array(repeating: nil, count: unreadableInputs.count))
    }

    func testSendScanOfUsdtAddressContinuesInSendSheet() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled, "USDT is not configured in this build")
        let recipient = "0x18503bD685aF84E6A7bC289898bAa1C3f5d8527E"
        let scanner = ScannerManager {}
        let app = configure(scanner)
        let navigation = NavigationViewModel()
        scanner.configure(
            app: app,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared,
            navigation: navigation,
            wallet: WalletViewModel()
        )
        var routes: [SendRoute?] = []

        await scanner.handleSendScan(recipient) { routes.append($0) }

        XCTAssertEqual(routes, [.usdtAddress(recipient: recipient, amount: "")])
        XCTAssertTrue(navigation.path.isEmpty)
    }

    func testDelayedImageCannotOverwriteReplacementPayment() async throws {
        let scanner = ScannerManager { XCTFail("Stale image must not play a success haptic") }
        let app = configure(scanner)
        let sheets = SheetViewModel()
        scanner.configure(app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                          settings: SettingsViewModel.shared, sheets: sheets)
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let started = expectation(description: "Image decoding started")
        var continuation: CheckedContinuation<QRCodePayload, Error>?
        var routes: [SendRoute?] = []
        let task = Task {
            await scanner.handleImageScan(context: .send, decode: {
                try await withCheckedThrowingContinuation {
                    continuation = $0
                    started.fulfill()
                }
            }) { routes.append($0) }
        }
        await fulfillment(of: [started], timeout: 2)
        sheets.hideSheet(reason: "Replace image origin")
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        let replacementID = sheets.activeSheetConfiguration?.presentationID
        app.resetSendState(ownerID: replacementID)
        app.lnurlPayData = LnurlPayData(
            uri: "https://example.com/new", callback: "https://example.com/callback",
            minSendable: 222_222, maxSendable: 222_222,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
        let replacementGeneration = app.sendStateGeneration
        try XCTUnwrap(continuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
        await task.value
        XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, replacementID)
        XCTAssertEqual(app.sendStateGeneration, replacementGeneration)
        XCTAssertEqual(app.lnurlPayData?.minSendable, 222_222)
        XCTAssertNil(app.scannedOnchainInvoice)
        XCTAssertTrue(routes.isEmpty, "The retiring image's completion must not navigate")
    }

    func testDelayedImageCannotOverwriteNewerScanInSameSend() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let previousToast = ToastWindowManager.shared.currentToast
        defer { ToastWindowManager.shared.currentToast = previousToast }
        for fails in [false, true] {
            ToastWindowManager.shared.currentToast = nil
            var haptics = 0
            let scanner = ScannerManager { haptics += 1 }
            let sheets = SheetViewModel()
            let app = configure(scanner, sheets: sheets)
            scanner.configure(app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                              settings: SettingsViewModel.shared, sheets: sheets)
            sheets.showSheet(.send, data: SendConfig(view: .options))
            let presentation = try XCTUnwrap(sheets.activeSheetConfiguration)
            let flow = try XCTUnwrap(presentation.sendState)
            let started = expectation(description: "Older photo decoding suspended")
            var continuation: CheckedContinuation<QRCodePayload, Error>?
            var staleRoutes: [SendRoute?] = []
            let task = Task {
                await scanner.handleImageScan(context: .send, decode: {
                    try await withCheckedThrowingContinuation {
                        continuation = $0
                        started.fulfill()
                    }
                }) { staleRoutes.append($0) }
            }
            await fulfillment(of: [started], timeout: 2)
            await scanner.handleSendScan(paymentURI + "?amount=0.00001") { route in
                if let route {
                    flow.navigationPath.append(route)
                }
            }
            XCTAssertEqual(app.scannedOnchainInvoice?.amountSatoshis, 1000)
            let generation = app.sendStateGeneration
            let path = flow.navigationPath
            XCTAssertFalse(path.isEmpty)
            if fails {
                try XCTUnwrap(continuation).resume(throwing: QRCodeImageDecoderError.invalidImage)
            } else {
                try XCTUnwrap(continuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
            }
            await task.value
            XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, presentation.presentationID)
            XCTAssertEqual(app.sendStateGeneration, generation)
            XCTAssertEqual(app.scannedOnchainInvoice?.amountSatoshis, 1000)
            XCTAssertEqual(flow.navigationPath, path)
            XCTAssertTrue(staleRoutes.isEmpty)
            XCTAssertEqual(haptics, 1)
            XCTAssertNil(ToastWindowManager.shared.currentToast)
        }
    }

    func testDelayedImageIsIgnoredAfterDismissalOrTaskCancellation() async throws {
        for cancelTask in [false, true] {
            let scanner = ScannerManager { XCTFail("Dismissed/cancelled image must not play a success haptic") }
            let app = configure(scanner)
            let sheets = SheetViewModel()
            scanner.configure(app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                              settings: SettingsViewModel.shared, sheets: sheets)
            sheets.showSheet(.send, data: SendConfig(view: .options))
            let started = expectation(description: "Image decoding suspended")
            var continuation: CheckedContinuation<QRCodePayload, Error>?
            var didComplete = false
            let task = Task {
                await scanner.handleImageScan(context: .send, decode: {
                    try await withCheckedThrowingContinuation {
                        continuation = $0
                        started.fulfill()
                    }
                }) { _ in didComplete = true }
            }
            await fulfillment(of: [started], timeout: 2)
            let generation = app.sendStateGeneration
            if cancelTask {
                task.cancel()
            } else {
                sheets.hideSheet(reason: "Close image origin")
            }
            try XCTUnwrap(continuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
            await task.value
            XCTAssertEqual(app.sendStateGeneration, generation)
            XCTAssertNil(app.scannedOnchainInvoice)
            XCTAssertFalse(didComplete)
        }
    }

    func testImageInCurrentPresentationStillProcessesNormally() async {
        var haptics = 0
        let scanner = ScannerManager { haptics += 1 }
        let app = configure(scanner)
        let sheets = SheetViewModel()
        scanner.configure(app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                          settings: SettingsViewModel.shared, sheets: sheets)
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var routes: [SendRoute?] = []
        await scanner.handleImageScan(context: .send, decode: { QRCodePayload(string: self.paymentURI, data: nil) }) {
            routes.append($0)
        }
        XCTAssertEqual(routes, [.amount])
        XCTAssertEqual(haptics, 1)
        XCTAssertNotNil(app.scannedOnchainInvoice)
        XCTAssertEqual(app.sendStateOwnerID, sheets.activeSheetConfiguration?.presentationID)
    }

    func testStaleImageFailureDoesNotShowToastInReplacement() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let previousToast = ToastWindowManager.shared.currentToast
        ToastWindowManager.shared.currentToast = nil
        defer { ToastWindowManager.shared.currentToast = previousToast }
        let scanner = ScannerManager {}
        let app = configure(scanner)
        let sheets = SheetViewModel()
        scanner.configure(app: app, sheets: sheets)
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let started = expectation(description: "Image decoding suspended before error")
        var continuation: CheckedContinuation<QRCodePayload, Error>?
        let task = Task {
            await scanner.handleImageScan(context: .send, decode: {
                try await withCheckedThrowingContinuation {
                    continuation = $0
                    started.fulfill()
                }
            })
        }
        await fulfillment(of: [started], timeout: 2)
        sheets.hideSheet(reason: "Dismiss image origin")
        sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
        try XCTUnwrap(continuation).resume(throwing: QRCodeImageDecoderError.invalidImage)
        await task.value
        XCTAssertNil(ToastWindowManager.shared.currentToast)
    }

    func testImageResolutionCannotCompleteAfterOriginDismissalOrReplacement() async throws {
        let oldOnchainResult = try await decode(invoice: paymentURI)
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        let previousToast = ToastWindowManager.shared.currentToast
        defer { ToastWindowManager.shared.currentToast = previousToast }
        for replace in [false, true] {
            for failResolution in [false, true] {
                ToastWindowManager.shared.currentToast = nil
                let sheets = SheetViewModel()
                let started = expectation(description: "Payment target resolution suspended")
                var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
                let scanner = ScannerManager {}
                let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
                    try await withCheckedThrowingContinuation {
                        continuation = $0
                        started.fulfill()
                    }
                })
                scanner.configure(app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                                  settings: SettingsViewModel.shared, sheets: sheets)
                sheets.showSheet(.send, data: SendConfig(view: .options))
                var routes: [SendRoute?] = []
                let task = Task {
                    await scanner.handleImageScan(context: .send, decode: {
                        QRCodePayload(string: "https://example.com/old-image", data: nil)
                    }) { routes.append($0) }
                }
                await fulfillment(of: [started], timeout: 2)
                sheets.hideSheet(reason: "Retire image during payment resolution")
                app.resetSendState()
                if replace {
                    sheets.showSheet(.send, data: SendConfig(view: .lnurlPayConfirm))
                    app.lnurlPayData = imageTestLnurl(amount: 222_222)
                }
                let generation = app.sendStateGeneration
                if failResolution {
                    try XCTUnwrap(continuation).resume(throwing: QRCodeImageDecoderError.invalidImage)
                } else {
                    try XCTUnwrap(continuation).resume(returning: replace ? oldOnchainResult : .lnurlPay(data: imageTestLnurl(amount: 999_000)))
                }
                await task.value
                XCTAssertEqual(app.sendStateGeneration, generation)
                XCTAssertEqual(app.lnurlPayData?.minSendable, replace ? 222_222 : nil)
                XCTAssertNil(app.scannedOnchainInvoice)
                XCTAssertTrue(routes.isEmpty)
                XCTAssertNil(ToastWindowManager.shared.currentToast)
            }
        }
    }

    func testSetupSheetQueuedBeforeALockDoesNotOpenAfterIt() async throws {
        let previousAdopted = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = previousAdopted }
        AdoptedPubkyReference.current = nil
        // Pubky sign-up opens its approval sheet only without a stored identity.
        let previousSession = try Keychain.loadString(key: .paykitSession)
        let previousSecretKey = try Keychain.loadString(key: .pubkySecretKey)
        try Keychain.delete(key: .paykitSession)
        try Keychain.delete(key: .pubkySecretKey)
        defer {
            if let previousSession {
                try? Keychain.saveString(key: .paykitSession, str: previousSession)
            }
            if let previousSecretKey {
                try? Keychain.saveString(key: .pubkySecretKey, str: previousSecretKey)
            }
        }
        XCTAssertFalse(try PubkyProfileManager.hasStoredIdentity())
        let routes: [(uri: String, sheet: SheetID)] = [
            ("https://btcpay.example/plugins/store123/samrock/protocol?setup=btc-chain&otp=abc123", .btcpayConnection),
            (
                "pubkyring://signup?hs=5jsjx1o6fzu6aeeo697r3i5rx15zq41kikcye8wtwdqm4nb4tryo" +
                    "&relay=https%3A%2F%2Frelay.example%2Finbox%2F" +
                    "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s&caps=%2Fpub%2Fexample%2F%3Arw",
                .pubkyAuthApproval
            ),
        ]

        func scanFromTheScanner(_ uri: String, lockingBeforeTheSheetOpens: Bool) async throws -> SheetConfiguration? {
            let sheets = SheetViewModel()
            sheets.showSheet(.scanner)
            let scanner = ScannerManager {}
            let app = configure(scanner, sheets: sheets)
            scanner.configure(
                app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                settings: SettingsViewModel.shared, sheets: sheets
            )
            await scanner.handleScan(uri, context: .main)
            // The scanner sheet is closing; the setup sheet opens after the replacement delay.
            XCTAssertNil(sheets.activeSheetConfiguration, uri)
            if lockingBeforeTheSheetOpens {
                scanner.invalidateScansForAppLock()
                app.noteAppLocked()
            }
            try await Task.sleep(nanoseconds: UInt64((SheetViewModel.replacementDelaySeconds + 0.3) * 1_000_000_000))
            return sheets.activeSheetConfiguration
        }

        for route in routes {
            let unlocked = try await scanFromTheScanner(route.uri, lockingBeforeTheSheetOpens: false)
            XCTAssertEqual(unlocked?.id, route.sheet, "Without a lock the scan opens its sheet")
            let locked = try await scanFromTheScanner(route.uri, lockingBeforeTheSheetOpens: true)
            XCTAssertNil(locked, "A \(route.sheet) sheet queued before the lock must not open after it")
        }
    }

    func testDeepLinkLookupFromBeforeALockIsDropped() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let started = expectation(description: "Deep link lookup suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let app = configure(ScannerManager {}, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        let link = Task { try await app.handleDeepLinkData(paymentURI) }
        await fulfillment(of: [started], timeout: 2)

        // The app locks while the lookup runs, and the user unlocks before it returns.
        app.noteAppLocked()
        try XCTUnwrap(continuation).resume(returning: decoded)
        do {
            try await link.value
            XCTFail("A deep link lookup from before the lock must be dropped")
        } catch is CancellationError {}

        XCTAssertNil(app.scannedOnchainInvoice)
        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    func testDeepLinkLookupFailingAfterALockIsDroppedWithoutItsError() async throws {
        let sheets = SheetViewModel()
        let started = expectation(description: "Deep link lookup suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let app = configure(ScannerManager {}, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        let link = Task { try await app.handleDeepLinkData(paymentURI) }
        await fulfillment(of: [started], timeout: 2)

        // The app locks while the lookup runs, and the lookup then fails.
        app.noteAppLocked()
        try XCTUnwrap(continuation).resume(throwing: URLError(.timedOut))
        do {
            try await link.value
            XCTFail("A deep link lookup from before the lock must be dropped")
        } catch is CancellationError {
        } catch {
            XCTFail("A lookup failing after the lock must not surface its error: \(error)")
        }
        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    func testDeepLinkLookupFailingBeforeALockKeepsItsError() async {
        let app = configure(ScannerManager {}, decodeInvoice: { _ in throw URLError(.timedOut) })

        do {
            try await app.handleDeepLinkData(paymentURI)
            XCTFail("The lookup must fail")
        } catch {
            XCTAssertFalse(error is CancellationError, "Without a lock the error reaches the caller")
        }
    }

    private func imageTestLnurl(amount: UInt64) -> LnurlPayData {
        LnurlPayData(uri: "https://example.com/pay", callback: "https://example.com/callback",
                     minSendable: amount, maxSendable: amount,
                     metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil)
    }

    private func configure(
        _ scanner: ScannerManager,
        sheets: SheetViewModel = SheetViewModel(),
        wallet: WalletViewModel? = nil,
        runningNodeBalanceSats: UInt64? = nil,
        decodeInvoice: @escaping (String) async throws -> BitkitCore.Scanner = { try await decode(invoice: $0) },
        arrange: (inout ScanPaymentOperations) -> Void = { _ in }
    ) -> AppViewModel {
        var operations = ScanPaymentOperations(
            state: {
                ScanPaymentState(
                    isNodeRunning: runningNodeBalanceSats != nil,
                    spendableOnchainBalanceSats: runningNodeBalanceSats ?? 0,
                    totalLightningBalanceSats: runningNodeBalanceSats ?? 0,
                    hasChannels: false,
                    hasUsableChannels: false
                )
            },
            canSendLightning: { _ in false },
            decodeInvoice: decodeInvoice
        )
        arrange(&operations)
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel(), scanPaymentOperations: operations)
        scanner.configure(
            app: app,
            currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared,
            wallet: wallet
        )
        return app
    }
}

// MARK: - NFC

extension ScannerManagerTests {
    func testNfcAvailabilityFollowsReader() {
        let reader = FakeNfcReader(.success(""))
        reader.isAvailable = false
        XCTAssertFalse(ScannerManager(nfcReader: reader) {}.isNfcReadingAvailable)
        reader.isAvailable = true
        XCTAssertTrue(ScannerManager(nfcReader: reader) {}.isNfcReadingAvailable)
    }

    func testNfcSendReadRoutesLikeAScannedQrCode() async {
        var hapticCount = 0
        let reader = FakeNfcReader(.success(paymentURI))
        let scanner = ScannerManager(nfcReader: reader) { hapticCount += 1 }
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        var routes: [SendRoute?] = []

        await scanner.handleSendNfcRead { routes.append($0) }

        XCTAssertEqual(reader.alertMessages, [t("other__nfc_alert")])
        XCTAssertEqual(routes, [.amount])
        XCTAssertEqual(hapticCount, 1)
        XCTAssertNotNil(app.scannedOnchainInvoice)
    }

    func testNfcGenericReadRoutesLikeAScannedQrCode() async {
        var hapticCount = 0
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(paymentURI))) { hapticCount += 1 }
        let app = configure(scanner)

        await scanner.handleNfcRead(context: .send)

        XCTAssertEqual(hapticCount, 1)
        XCTAssertNotNil(app.scannedOnchainInvoice)
    }

    func testFailedNfcReadCompletesWithoutRoute() async {
        let previousToast = ToastWindowManager.shared.currentToast
        defer { ToastWindowManager.shared.currentToast = previousToast }
        for error in [NfcReadError.cancelled, .timedOut, .noPaymentRequest, .multiplePaymentRequests, .unavailable] {
            ToastWindowManager.shared.currentToast = nil
            let scanner = ScannerManager(nfcReader: FakeNfcReader(.failure(error))) {
                XCTFail("A failed NFC read must not play a success haptic")
            }
            let app = configure(scanner)
            var routes: [SendRoute?] = []

            await scanner.handleSendNfcRead { routes.append($0) }

            XCTAssertEqual(routes, [nil], "\(error)")
            XCTAssertNil(app.scannedOnchainInvoice, "\(error)")
            // The payer sees why the read failed, except when they cancelled it or it timed out.
            let shown = ToastWindowManager.shared.currentToast
            if error.isSilent {
                XCTAssertNil(shown, "\(error)")
            } else {
                XCTAssertEqual(shown?.title, t("other__nfc_error_header"), "\(error)")
                XCTAssertEqual(shown?.description, error.message, "\(error)")
            }
        }
    }

    func testNfcReadErrorAfterTheScannerVisitEndsShowsNoToast() async {
        let previousToast = ToastWindowManager.shared.currentToast
        defer { ToastWindowManager.shared.currentToast = previousToast }
        ToastWindowManager.shared.currentToast = nil
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.failure(.noPaymentRequest))) {}
        _ = configure(scanner)
        var checks = 0
        // The payer leaves the scanner, or the app locks, while the NFC sheet is up.
        func isOnVisit() -> Bool {
            checks += 1
            return checks == 1
        }

        await scanner.handleSendNfcRead(isCurrent: isOnVisit) { _ in }

        XCTAssertNil(ToastWindowManager.shared.currentToast, "A read that ends after its visit must not show an error")
    }

    func testCameraScanFromBeforeALockDoesNotRoute() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let started = expectation(description: "Lookup suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        let scan = Task { await scanner.handleScan(paymentURI, context: .main) }
        await fulfillment(of: [started], timeout: 2)

        // The app locks while the lookup runs, and the payer unlocks before it returns.
        scanner.invalidateScansForAppLock()
        try XCTUnwrap(continuation).resume(returning: decoded)
        await scan.value

        XCTAssertNil(app.scannedOnchainInvoice, "A scan from before the lock must not open Send after the unlock")
    }

    func testAUserScanIsRunningOnlyWhileItHoldsTheLock() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let started = expectation(description: "Lookup suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        XCTAssertFalse(scanner.isUserScanRunning)
        let scan = Task { await scanner.handleScan(paymentURI, context: .main) }
        await fulfillment(of: [started], timeout: 2)

        XCTAssertTrue(scanner.isUserScanRunning, "A contact link is refused while the user's scan runs")
        try XCTUnwrap(continuation).resume(returning: decoded)
        await scan.value
        XCTAssertFalse(scanner.isUserScanRunning)
    }

    func testSendScanFromBeforeALockDoesNotRoute() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let started = expectation(description: "Lookup suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        var routes: [SendRoute?] = []
        func record(_ route: SendRoute?) {
            routes.append(route)
        }
        let scan = Task { await scanner.handleSendScan(paymentURI, completion: record) }
        await fulfillment(of: [started], timeout: 2)

        scanner.invalidateScansForAppLock()
        try XCTUnwrap(continuation).resume(returning: decoded)
        await scan.value

        XCTAssertTrue(routes.allSatisfy { $0 == nil }, "A scan from before the lock must not route after the unlock")
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testNearbyRequestWithARequiredParameterIsRefused() async {
        let required = "\(paymentURI)?amount=0.001&REQ-POP=callback%3a"
        XCTAssertFalse(ScannerManager.isNearbyPaymentRequest(required))
        XCTAssertFalse(ScannerManager.isNearbyPaymentRequest("\(paymentURI)?\u{301}&req-pop=callback%3a"))
        XCTAssertFalse(ScannerManager.isNearbyPaymentRequest("bitcoin:?lightning=\(PosNfcFixtures.squareInvoice)&req-pop=x"))
        XCTAssertTrue(ScannerManager.isNearbyPaymentRequest("\(paymentURI)?amount=0.001&pop=callback%3a"))

        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(required))) {
            XCTFail("An NFC request with a required parameter must not play a success haptic")
        }
        let app = configure(scanner)
        var routes: [SendRoute?] = []
        await scanner.handleSendNfcRead { routes.append($0) }
        XCTAssertEqual(routes, [nil])
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testNearbyRequestRoutesWithQuickPaySuppressed() async {
        var hapticCount = 0
        let scanner = ScannerManager { hapticCount += 1 }
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        var suppressedAtRoute: [Bool] = []
        var routes: [SendRoute?] = []

        await scanner.handleSendNearbyRequest(paymentURI) { route in
            routes.append(route)
            suppressedAtRoute.append(app.isQuickPaySuppressed)
        }

        XCTAssertEqual(routes, [.amount])
        XCTAssertEqual(suppressedAtRoute, [true])
        XCTAssertFalse(app.isQuickPaySuppressed)
        XCTAssertEqual(hapticCount, 1)
    }

    func testNearbyAllowlistAcceptsPaymentSchemesOnly() {
        let invoice = PosNfcFixtures.squareInvoice
        for uri in ["bitcoin:bcrt1qexample", "BITCOIN:BCRT1Q", "lightning:\(invoice)", "lightning:\(invoice.lowercased())",
                    "ethereum:0xabc@42161", " bitcoin:bcrt1q?lightning=\(invoice) ", "bitcoin:bcrt1q?amount=0.1&label=lightning",
                    "lightning:\(ChannelFreeRailTests.invoice)", PosNfcFixtures.squareUri, PosNfcFixtures.bip321Uri]
        {
            XCTAssertTrue(ScannerManager.isNearbyPaymentRequest(uri), uri)
        }
        for uri in authURIs + nearbyNetworkLookups + ["lnurlw://example.com/w", "lnurlc://example.com/c", "LNURL1DP68GURN8GHJ7",
                                                      "lightning:lno1qgsqvgnwgcg35z6ee2h3yczraddm72xrfua9uve2rlrm9deu7xyfzr",
                                                      "bcrt1qexample", "bitcoin:?lno=lno1qgsq", "BITCOIN:?amount=0.001",
                                                      "bitcoin:?bcrt=bcrt1qexample", "bitcoin:?BC=x&lightning=\(invoice)",
                                                      "lnbcrt10u1pjexample", "lightning:lnbcrt1", "lightning:lnsb1qqqqqq",
                                                      "lightning:\(PosNfcFixtures.squareInvoice.dropLast())x",
                                                      "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw374y",
                                                      "https://example.com", "bitkit://contact/abc", "02aaaa@127.0.0.1:9735", ""]
        {
            XCTAssertFalse(ScannerManager.isNearbyPaymentRequest(uri), uri)
        }
    }

    /// Requests the decoder would resolve over the network before the user picked them.
    private var nearbyNetworkLookups: [String] {
        [
            "LIGHTNING:LNURL1DP68GURN8GHJ7", "lnurlp://example.com/pay", "lightning:alice@example.com",
            "bitcoin:bcrt1q?amount=0.1&lightning=LNURL1DP68GURN8GHJ7", "bitcoin:?lightning=lnurl1dp68gurn8ghj7",
            "lightning:lnsb@example.com", "bitcoin:?lightning=lnsb@example.com", "bitcoin:bcrt1q?lightning=lnsb@example.com",
            "lightning:lnbc@example.com", "bitcoin:bcrt1q?lightning=lntb1@example.com",
            // A combining mark after `?` or `&` hides the delimiter from a `Character` split, not from the decoder.
            "bitcoin:?\u{301}&lightning=alice@example.com", "bitcoin:bcrt1q?amount=0.1&\u{301}&lightning=LNURL1DP68GURN8GHJ7",
            // Each repeated Lightning value is checked: the decoder takes the last one with an address, the first without.
            "bitcoin:bcrt1q?lightning=\(PosNfcFixtures.squareInvoice)&lightning=LNURL1DP68GURN8GHJ7",
            "bitcoin:?lightning=\(PosNfcFixtures.squareInvoice)&lightning=LNURL1DP68GURN8GHJ7",
            "bitcoin:?lightning=LNURL1DP68GURN8GHJ7&LIGHTNING=\(PosNfcFixtures.squareInvoice)",
        ]
    }

    func testNearbyRequestDoesNotResolveAnLnurlBeforeReview() async {
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { uri in
            XCTFail("Bluetooth discovery alone must not decode \(uri)")
            return .pubkyAuth(data: "pubkyauth://example")
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )

        for uri in nearbyNetworkLookups {
            let sendWasTaken = await scanner.handleSendNearbyRequest(uri) { XCTAssertNil($0, uri) }
            let mainWasTaken = await scanner.handleNearbyRequest(uri, context: .main)
            XCTAssertFalse(sendWasTaken, uri)
            XCTAssertFalse(mainWasTaken, uri)
        }
    }

    func testNearbyRequestRefusesNonPaymentPayloads() async {
        let scanner = ScannerManager { XCTFail("A refused Bluetooth payload must not play a success haptic") }
        let app = configure(scanner)
        var routes: [SendRoute?] = []

        for uri in authURIs + ["lnurlw://example.com/withdraw", "bitkit://contact/abc"] {
            let wasTaken = await scanner.handleSendNearbyRequest(uri) { routes.append($0) }
            XCTAssertFalse(wasTaken, uri)
        }
        let mainWasTaken = await scanner.handleNearbyRequest("pubkyauth://signin", context: .main)

        XCTAssertFalse(mainWasTaken)
        XCTAssertEqual(routes, Array(repeating: nil, count: authURIs.count + 2))
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testNearbyRequestRefusesDecodedNonPaymentTypes() async {
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in .pubkyAuth(data: "pubkyauth://example") })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        var routes: [SendRoute?] = []

        let wasTaken = await scanner.handleSendNearbyRequest("lightning:\(PosNfcFixtures.squareInvoice)") { routes.append($0) }

        XCTAssertFalse(wasTaken)
        XCTAssertEqual(routes, [nil])
    }

    func testNearbyRequestCannotRouteAfterItsScannerCloses() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let started = expectation(description: "Nearby request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var routes: [SendRoute?] = []
        let task = Task { await scanner.handleSendNearbyRequest(paymentURI) { routes.append($0) } }

        await fulfillment(of: [started], timeout: 2)
        sheets.hideSheet(reason: "User left the scanner during a nearby request")
        try XCTUnwrap(continuation).resume(returning: decoded)
        let wasTaken = await task.value

        XCTAssertFalse(wasTaken)
        XCTAssertTrue(routes.isEmpty)
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testNearbyRequestCannotRouteAfterTheSendSheetMovesOn() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let started = expectation(description: "Nearby request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var navigationPath: [SendRoute] = []
        var routes: [SendRoute?] = []
        let task = Task {
            await scanner.handleSendNearbyRequest(paymentURI, isCurrent: { navigationPath.isEmpty }) { routes.append($0) }
        }

        await fulfillment(of: [started], timeout: 2)
        navigationPath.append(.manual)
        try XCTUnwrap(continuation).resume(returning: decoded)
        let wasTaken = await task.value

        XCTAssertFalse(wasTaken)
        XCTAssertTrue(routes.isEmpty)
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
    }

    func testNfcReadCannotRouteAfterItsSendSheetCloses() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let started = expectation(description: "NFC request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(paymentURI))) {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var routes: [SendRoute?] = []
        let task = Task { await scanner.handleSendNfcRead { routes.append($0) } }

        await fulfillment(of: [started], timeout: 2)
        sheets.hideSheet(reason: "User left the Send sheet during an NFC request")
        try XCTUnwrap(continuation).resume(returning: decoded)
        await task.value

        XCTAssertTrue(routes.allSatisfy { $0 == nil })
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testNfcReadCannotRouteAfterTheAppLocks() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let started = expectation(description: "NFC request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(paymentURI))) {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var routes: [SendRoute?] = []
        let task = Task { await scanner.handleSendNfcRead { routes.append($0) } }

        await fulfillment(of: [started], timeout: 2)
        // The payer leaves the app mid-decode, and it locks behind the PIN with the Send sheet still set.
        scanner.invalidateScansForAppLock()
        try XCTUnwrap(continuation).resume(returning: decoded)
        await task.value

        XCTAssertTrue(routes.allSatisfy { $0 == nil })
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    func testMainScannerRouteDoesNotOpenOnceTheAppLocks() async throws {
        func routeFromTheScanner(lockingBeforeTheSheetOpens: Bool) async throws -> SheetConfiguration? {
            let sheets = SheetViewModel()
            sheets.showSheet(.scanner)
            let scanner = ScannerManager {}
            let app = configure(scanner, sheets: sheets)
            scanner.configure(
                app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
                settings: SettingsViewModel.shared, sheets: sheets
            )
            await scanner.handleNearbyRequest(paymentURI, context: .main)
            // The scanner sheet is closing; the payment sheet opens after the replacement delay.
            XCTAssertNil(sheets.activeSheetConfiguration)
            if lockingBeforeTheSheetOpens {
                scanner.invalidateScansForAppLock()
            }
            try await Task.sleep(nanoseconds: UInt64((SheetViewModel.replacementDelaySeconds + 0.3) * 1_000_000_000))
            return sheets.activeSheetConfiguration
        }

        let unlocked = try await routeFromTheScanner(lockingBeforeTheSheetOpens: false)
        XCTAssertNotNil(unlocked, "Without a lock the request opens its payment sheet")
        let locked = try await routeFromTheScanner(lockingBeforeTheSheetOpens: true)
        XCTAssertNil(locked, "A request routed just before the lock must not open after it")
    }

    func testASheetThatReplacedTheScannerDuringADecodeSurvivesALock() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let started = expectation(description: "Nearby request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        let task = Task { await scanner.handleNearbyRequest(paymentURI, context: .main) }
        await fulfillment(of: [started], timeout: 2)

        // A received payment replaces the scanner while the request decodes; the request then routes nothing.
        sheets.showSheet(.receivedTx)
        try XCTUnwrap(continuation).resume(returning: decoded)
        _ = await task.value
        scanner.invalidateScansForAppLock()
        try await Task.sleep(nanoseconds: UInt64((SheetViewModel.replacementDelaySeconds + 0.3) * 1_000_000_000))

        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .receivedTx, "A lock must cancel only the scan's own route")
    }

    func testNfcReadCannotRouteAfterTheSendSheetMovesOn() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let started = expectation(description: "NFC request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(paymentURI))) {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var navigationPath: [SendRoute] = []
        var routes: [SendRoute?] = []
        let task = Task {
            await scanner.handleSendNfcRead(isCurrent: { navigationPath.isEmpty }) { routes.append($0) }
        }

        await fulfillment(of: [started], timeout: 2)
        navigationPath.append(.manual)
        try XCTUnwrap(continuation).resume(returning: decoded)
        await task.value

        XCTAssertTrue(routes.allSatisfy { $0 == nil })
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .send)
    }

    func testNfcReadCannotRouteAfterLeavingAndReturningToTheScanner() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let navigation = NavigationViewModel()
        let started = expectation(description: "NFC request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(paymentURI))) {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, navigation: navigation, sheets: sheets
        )
        sheets.showSheet(.scanner)
        let task = Task { await scanner.handleNfcRead(context: .main) }

        await fulfillment(of: [started], timeout: 2)
        navigation.path.append(.savingsWallet)
        navigation.path.removeLast()
        try XCTUnwrap(continuation).resume(returning: decoded)
        await task.value

        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertNil(app.scannedOnchainInvoice, "A read from an earlier visit must not route")
    }

    func testRefusedNearbyRequestOnMainScannerIsNotTaken() async {
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let scanner = ScannerManager {}
        let expired = LightningInvoice(
            bolt11: "lnbcrt1expired",
            paymentHash: Data(repeating: 1, count: 32),
            amountSatoshis: 1000,
            timestampSeconds: 0,
            expirySeconds: 0,
            isExpired: true,
            description: nil,
            networkType: .regtest,
            payeeNodeId: nil
        )
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in .lightning(invoice: expired) })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )

        let wasTaken = await scanner.handleNearbyRequest("lightning:\(PosNfcFixtures.squareInvoice)", context: .main)

        XCTAssertFalse(wasTaken)
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .scanner)
    }

    func testNearbyRequestReportsTakenWhenItRoutes() async {
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )

        let wasTaken = await scanner.handleSendNearbyRequest(paymentURI) { _ in }

        XCTAssertTrue(wasTaken)
    }

    func testUserScanTakesOverFromADecodingNearbyRequest() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let nearbyURI = "bitcoin:bcrt1qnearbyrequest"
        let sheets = SheetViewModel()
        let started = expectation(description: "Nearby request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(paymentURI))) {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { input in
            guard input.contains("nearbyrequest") else { return decoded }
            return try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var nearbyRoutes: [SendRoute?] = []
        let task = Task {
            await scanner.handleSendNearbyRequest(nearbyURI) { nearbyRoutes.append($0) }
        }
        await fulfillment(of: [started], timeout: 2)

        var routes: [SendRoute?] = []
        var suppressedAtUserRoute: [Bool] = []
        await scanner.handleSendNfcRead { route in
            routes.append(route)
            suppressedAtUserRoute.append(app.isQuickPaySuppressed)
        }
        try XCTUnwrap(continuation).resume(returning: decoded)
        let wasTaken = await task.value

        XCTAssertEqual(routes, [.amount])
        XCTAssertEqual(suppressedAtUserRoute, [false], "QuickPay must apply to the user's own read")
        XCTAssertFalse(wasTaken)
        XCTAssertTrue(nearbyRoutes.allSatisfy { $0 == nil })
        XCTAssertFalse(app.isQuickPaySuppressed)

        // The lock is free again for the next read.
        var nextRoutes: [SendRoute?] = []
        await scanner.handleSendScan(paymentURI) { nextRoutes.append($0) }
        XCTAssertEqual(nextRoutes, [.amount])
    }

    func testUserScanGetsQuickPayAfterNearbyRequestsFromTwoVisits() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let held = HeldDecoder()
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.success(paymentURI))) {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { try await held.decode($0, else: decoded) })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var scannerVisit = 0
        func visitCheck() -> () -> Bool {
            let visit = scannerVisit
            return { scannerVisit == visit }
        }
        let oldNearby = Task {
            await scanner.handleSendNearbyRequest("bitcoin:bcrt1qheldnearbyone", isCurrent: visitCheck()) { _ in }
        }
        await fulfillment(of: [held.started("bitcoin:bcrt1qheldnearbyone")], timeout: 2)

        // The payer leaves the scanner and comes back while the first request decodes, and a second one arrives.
        scannerVisit += 1
        let newNearby = Task {
            await scanner.handleSendNearbyRequest("bitcoin:bcrt1qheldnearbytwo", isCurrent: visitCheck()) { _ in }
        }
        await fulfillment(of: [held.started("bitcoin:bcrt1qheldnearbytwo")], timeout: 2)

        var suppressedAtUserRoute: [Bool] = []
        await scanner.handleSendNfcRead(isCurrent: visitCheck()) { _ in
            suppressedAtUserRoute.append(app.isQuickPaySuppressed)
        }

        XCTAssertEqual(suppressedAtUserRoute, [false], "The earlier visit's request must not suppress QuickPay for the user's read")

        held.resume("bitcoin:bcrt1qheldnearbyone", with: decoded)
        held.resume("bitcoin:bcrt1qheldnearbytwo", with: decoded)
        _ = await (oldNearby.value, newNearby.value)
        XCTAssertFalse(app.isQuickPaySuppressed)
    }

    func testNearbyRequestWaitsForASelectedPhoto() async throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        let started = expectation(description: "Photo loading suspended")
        var continuation: CheckedContinuation<QRCodePayload, Error>?
        func loadPhoto() async throws -> QRCodePayload {
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        XCTAssertFalse(scanner.isUserScanRunning)
        let photo = Task { await scanner.handleImageScan(context: .main, decode: loadPhoto) }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(scanner.isUserScanRunning, "A contact link is refused while the selected photo loads")

        let nearbyURI = "bitcoin:bcrt1q59y53uy2h02dlqn76n824ns3maupd3mx4lfm0y"
        let wasTaken = await scanner.handleNearbyRequest(nearbyURI, context: .main)
        XCTAssertFalse(wasTaken, "A nearby request must not open while the selected photo loads")

        try XCTUnwrap(continuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
        await photo.value
        XCTAssertFalse(scanner.isUserScanRunning)
        XCTAssertEqual(app.scannedOnchainInvoice?.address, "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x")
    }

    func testPhotoTakesOverABluetoothRequestAlreadyDecoding() async throws {
        let nearbyURI = "bitcoin:bcrt1q59y53uy2h02dlqn76n824ns3maupd3mx4lfm0y"
        let nearbyDecoded = try await decode(invoice: nearbyURI)
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let scanner = ScannerManager {}
        let nearbyStarted = expectation(description: "Bluetooth request decoding suspended")
        var nearbyContinuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        let app = configure(scanner, sheets: sheets, decodeInvoice: { input in
            guard input.contains("59y53uy2") else { return try await decode(invoice: input) }
            return try await withCheckedThrowingContinuation {
                nearbyContinuation = $0
                nearbyStarted.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        let nearby = Task { await scanner.handleNearbyRequest(nearbyURI, context: .main) }
        await fulfillment(of: [nearbyStarted], timeout: 2)
        XCTAssertFalse(scanner.isUserScanRunning, "A Bluetooth request is no user scan")

        let photoStarted = expectation(description: "Photo loading suspended")
        var photoContinuation: CheckedContinuation<QRCodePayload, Error>?
        func loadPhoto() async throws -> QRCodePayload {
            try await withCheckedThrowingContinuation {
                photoContinuation = $0
                photoStarted.fulfill()
            }
        }
        let photo = Task { await scanner.handleImageScan(context: .main, decode: loadPhoto) }
        await fulfillment(of: [photoStarted], timeout: 2)

        // The Bluetooth request finishes decoding while the photo still loads.
        try XCTUnwrap(nearbyContinuation).resume(returning: nearbyDecoded)
        let wasTaken = await nearby.value
        XCTAssertFalse(wasTaken, "The picked photo takes over a Bluetooth request still decoding")

        try XCTUnwrap(photoContinuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
        await photo.value
        XCTAssertEqual(app.scannedOnchainInvoice?.address, "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x")
    }

    func testPhotoStillLoadingFromAClosedScannerDoesNotHoldTheNextOne() async throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        let started = expectation(description: "Photo loading suspended")
        var continuation: CheckedContinuation<QRCodePayload, Error>?
        func loadPhoto() async throws -> QRCodePayload {
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        let photo = Task { await scanner.handleImageScan(context: .main, decode: loadPhoto) }
        await fulfillment(of: [started], timeout: 2)

        // The user closes that scanner and opens it again; the old photo is still loading.
        sheets.hideSheet()
        sheets.showSheet(.scanner)
        let wasTaken = await scanner.handleNearbyRequest(paymentURI, context: .main)
        XCTAssertTrue(wasTaken, "A photo from a closed scanner must not hold Bluetooth on the next visit")

        try XCTUnwrap(continuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
        await photo.value
    }

    func testPhotoFromAnEarlierSendOptionsVisitNeitherHoldsNorRoutes() async throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        var isOnFirstVisit = true
        let started = expectation(description: "Photo loading suspended")
        var continuation: CheckedContinuation<QRCodePayload, Error>?
        func loadPhoto() async throws -> QRCodePayload {
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        var photoRoutes: [SendRoute?] = []
        func isOnVisit() -> Bool {
            isOnFirstVisit
        }
        func record(_ route: SendRoute?) {
            photoRoutes.append(route)
        }
        let photo = Task { await scanner.handleImageScan(context: .send, isCurrent: isOnVisit, decode: loadPhoto, completion: record) }
        await fulfillment(of: [started], timeout: 2)

        // Enter Manually and Back: the sheet stays open, but Send Options starts a new scanner visit.
        isOnFirstVisit = false
        let wasTaken = await scanner.handleSendNearbyRequest(paymentURI) { _ in }
        XCTAssertTrue(wasTaken, "A photo from an earlier Send Options visit must not hold Bluetooth")

        try XCTUnwrap(continuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
        await photo.value
        XCTAssertTrue(photoRoutes.allSatisfy { $0 == nil }, "The earlier visit's photo must not route")
    }

    func testPhotoFromAnEarlierFullScreenScannerVisitDoesNotRoute() async throws {
        let navigation = NavigationViewModel()
        navigation.path = [.scanner]
        let scanner = ScannerManager {}
        let app = configure(scanner)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, navigation: navigation, sheets: SheetViewModel()
        )
        let started = expectation(description: "Photo loading suspended")
        var continuation: CheckedContinuation<QRCodePayload, Error>?
        func loadPhoto() async throws -> QRCodePayload {
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        let photo = Task { await scanner.handleImageScan(context: .main, decode: loadPhoto) }
        await fulfillment(of: [started], timeout: 2)

        // The user leaves the scanner and opens it again: the same path, but a new visit.
        navigation.path = []
        navigation.path = [.scanner]

        try XCTUnwrap(continuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
        await photo.value
        XCTAssertNil(app.scannedOnchainInvoice, "The earlier visit's photo must not open its payment")
    }

    func testBluetoothWaitsForEveryPickedPhoto() async throws {
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        let started = expectation(description: "First photo loading suspended")
        var continuation: CheckedContinuation<QRCodePayload, Error>?
        func loadSlowPhoto() async throws -> QRCodePayload {
            try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        func loadPhotoWithoutQrCode() async throws -> QRCodePayload {
            throw QRCodeImageDecoderError.noQRCode
        }
        let slowPhoto = Task { await scanner.handleImageScan(context: .main, decode: loadSlowPhoto) }
        await fulfillment(of: [started], timeout: 2)

        // A second photo finishes first; the first one is still loading.
        await scanner.handleImageScan(context: .main, decode: loadPhotoWithoutQrCode)
        let nearbyURI = "bitcoin:bcrt1q59y53uy2h02dlqn76n824ns3maupd3mx4lfm0y"
        let wasTaken = await scanner.handleNearbyRequest(nearbyURI, context: .main)
        XCTAssertFalse(wasTaken, "Bluetooth must wait while any picked photo still loads")

        try XCTUnwrap(continuation).resume(returning: QRCodePayload(string: paymentURI, data: nil))
        await slowPhoto.value
        XCTAssertEqual(app.scannedOnchainInvoice?.address, "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x")
    }

    func testPhotoWithoutAQrCodeReleasesNearbyRequests() async {
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        func loadPhoto() async throws -> QRCodePayload {
            throw QRCodeImageDecoderError.noQRCode
        }
        await scanner.handleImageScan(context: .main, decode: loadPhoto)

        let wasTaken = await scanner.handleNearbyRequest(paymentURI, context: .main)
        XCTAssertTrue(wasTaken)
    }

    func testNodeSetupScannerDoesNotReadNearbyRequests() {
        XCTAssertTrue(ScannerScreen.readsNearby(context: .main, path: [.scanner]))
        XCTAssertFalse(ScannerScreen.readsNearby(context: .main, path: [.fundManual(nodeUri: nil), .scanner]))
        XCTAssertFalse(ScannerScreen.readsNearby(context: .electrum, path: [.electrumSettings, .scanner]))
    }

    func testMainScannerQrTakesOverFromADecodingNearbyRequest() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        sheets.showSheet(.scanner)
        let started = expectation(description: "Nearby request decoding suspended")
        var continuation: CheckedContinuation<BitkitCore.Scanner, Error>?
        var decodedInputs: [String] = []
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { input in
            decodedInputs.append(input)
            guard input.contains("nearbyrequest") else { return decoded }
            return try await withCheckedThrowingContinuation {
                continuation = $0
                started.fulfill()
            }
        })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        let task = Task {
            await scanner.handleNearbyRequest("bitcoin:bcrt1qnearbyrequest", context: .main)
        }
        await fulfillment(of: [started], timeout: 2)

        await scanner.handleScan(paymentURI, context: .main)
        try XCTUnwrap(continuation).resume(returning: decoded)
        let wasTaken = await task.value

        XCTAssertFalse(wasTaken)
        XCTAssertEqual(decodedInputs.count, 2, "The QR code must be decoded while the nearby request is pending")
        XCTAssertNotNil(app.scannedOnchainInvoice)
    }

    func testBluetoothRequestCannotRouteWhileAnNfcReadIsOpen() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let reader = HeldNfcReader()
        let scanner = ScannerManager(nfcReader: reader) {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { _ in decoded })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        var nfcRoutes: [SendRoute?] = []
        let nfcTask = Task { await scanner.handleSendNfcRead { nfcRoutes.append($0) } }
        await fulfillment(of: [reader.started], timeout: 2)

        var nearbyRoutes: [SendRoute?] = []
        let wasTaken = await scanner.handleSendNearbyRequest("bitcoin:bcrt1qnearbyrequest") { nearbyRoutes.append($0) }
        reader.finish(.success(paymentURI))
        await nfcTask.value

        XCTAssertFalse(wasTaken, "The Bluetooth request must wait for the open NFC read")
        XCTAssertTrue(nearbyRoutes.allSatisfy { $0 == nil })
        XCTAssertEqual(nfcRoutes, [.amount])
    }

    func testFailedNfcReadReleasesTheScanLock() async {
        let sheets = SheetViewModel()
        sheets.showSheet(.send, data: SendConfig(view: .options))
        let scanner = ScannerManager(nfcReader: FakeNfcReader(.failure(.cancelled))) {}
        let app = configure(scanner, sheets: sheets)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        var nfcRoutes: [SendRoute?] = []
        await scanner.handleSendNfcRead { nfcRoutes.append($0) }

        let wasTaken = await scanner.handleSendNearbyRequest(paymentURI) { _ in }

        XCTAssertEqual(nfcRoutes, [nil])
        XCTAssertTrue(wasTaken)
    }

    // MARK: Scan ownership per scanner visit

    func testSendCameraScanCannotRouteAfterEnterManually() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let held = HeldDecoder()
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { try await held.decode($0, else: decoded) })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var navigationPath: [SendRoute] = []
        var routes: [SendRoute?] = []
        let task = Task {
            await scanner.handleSendScan("bitcoin:bcrt1qheldscan", isCurrent: { navigationPath.isEmpty }) { routes.append($0) }
        }
        await fulfillment(of: [held.started("bitcoin:bcrt1qheldscan")], timeout: 2)

        // The payer taps Enter Manually while the scan decodes.
        navigationPath.append(.manual)
        held.resume("bitcoin:bcrt1qheldscan", with: decoded)
        await task.value

        XCTAssertTrue(routes.isEmpty, "A scan from before Enter Manually must not route")
        XCTAssertNil(app.scannedOnchainInvoice)
        XCTAssertEqual(navigationPath, [.manual])
    }

    func testMainCameraScanCannotRouteAfterLeavingAndReturningToTheScanner() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let navigation = NavigationViewModel()
        let held = HeldDecoder()
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { try await held.decode($0, else: decoded) })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, navigation: navigation, sheets: sheets
        )
        let task = Task { await scanner.handleScan("bitcoin:bcrt1qheldscan", context: .main) }
        await fulfillment(of: [held.started("bitcoin:bcrt1qheldscan")], timeout: 2)

        navigation.path.append(.savingsWallet)
        navigation.path.removeLast()
        held.resume("bitcoin:bcrt1qheldscan", with: decoded)
        await task.value

        XCTAssertNil(app.scannedOnchainInvoice, "A camera scan from an earlier visit must not route")
    }

    func testScanAfterReopeningTheScannerIsHandledWhileTheOldLookupRuns() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let held = HeldDecoder()
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { try await held.decode($0, else: decoded) })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.scanner)
        let oldScan = Task { await scanner.handleScan("bitcoin:bcrt1qheldscan", context: .main) }
        await fulfillment(of: [held.started("bitcoin:bcrt1qheldscan")], timeout: 2)

        // The user closes the scanner and opens it again while the first lookup runs, then scans again.
        sheets.hideSheet(reason: "Close the scanner")
        sheets.showSheet(.scanner)
        await scanner.handleScan(paymentURI, context: .main)

        XCTAssertEqual(held.decodedInputs, ["bitcoin:bcrt1qheldscan", paymentURI], "The new scan must not wait for the old lookup")
        XCTAssertNotNil(app.scannedOnchainInvoice)

        held.resume("bitcoin:bcrt1qheldscan", with: decoded)
        await oldScan.value
    }

    func testSendScanAfterReturningFromEnterManuallyIsHandledWhileTheOldLookupRuns() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let sheets = SheetViewModel()
        let held = HeldDecoder()
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { try await held.decode($0, else: decoded) })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.send, data: SendConfig(view: .options))
        var navigationPath: [SendRoute] = []
        var scannerVisit = 0
        func visitCheck() -> () -> Bool {
            let visit = scannerVisit
            return { navigationPath.isEmpty && scannerVisit == visit }
        }
        var oldRoutes: [SendRoute?] = []
        let oldScan = Task {
            await scanner.handleSendScan("bitcoin:bcrt1qheldscan", isCurrent: visitCheck()) { oldRoutes.append($0) }
        }
        await fulfillment(of: [held.started("bitcoin:bcrt1qheldscan")], timeout: 2)

        // Enter Manually, then Back.
        navigationPath.append(.manual)
        scannerVisit += 1
        navigationPath.removeLast()
        var routes: [SendRoute?] = []
        await scanner.handleSendScan(paymentURI, isCurrent: visitCheck()) { routes.append($0) }

        XCTAssertEqual(routes, [.amount], "The new scan must not wait for the old lookup")

        held.resume("bitcoin:bcrt1qheldscan", with: decoded)
        await oldScan.value
        XCTAssertTrue(oldRoutes.isEmpty, "The old scan must not route")
    }

    func testElectrumScanKeepsTheLockUntilItFinishes() async throws {
        let started = expectation(description: "Electrum connection suspended")
        var continuation: CheckedContinuation<ScannerManager.ElectrumScanResult?, Never>?
        var connections: [String] = []
        let scanner = ScannerManager {}
        scanner.electrumScan = { _, uri in
            connections.append(uri)
            guard connections.count == 1 else { return nil }
            return await withCheckedContinuation {
                continuation = $0
                started.fulfill()
            }
        }
        let navigation = NavigationViewModel()
        let app = configure(scanner)
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, navigation: navigation
        )
        navigation.path = [.electrumSettings, .scanner]
        let firstScan = Task { await scanner.handleScan("first.example:50001", context: .electrum) }
        await fulfillment(of: [started], timeout: 2)

        // Back to Electrum Settings and into the scanner again while the first server connects.
        navigation.path.removeLast()
        navigation.path.append(.scanner)
        await scanner.handleScan("second.example:50001", context: .electrum)
        XCTAssertEqual(connections, ["first.example:50001"], "A second server must wait for the first connection")

        try XCTUnwrap(continuation).resume(returning: nil)
        await firstScan.value
        navigation.path = [.electrumSettings, .scanner]
        await scanner.handleScan("second.example:50001", context: .electrum)
        XCTAssertEqual(connections, ["first.example:50001", "second.example:50001"])
    }

    func testStaleScanCompletionNeitherBlocksNorReleasesANewerScan() async throws {
        let decoded = try await decode(invoice: paymentURI)
        let firstURI = "bitcoin:bcrt1qheldfirst"
        let secondURI = "bitcoin:bcrt1qheldsecond"
        let sheets = SheetViewModel()
        let held = HeldDecoder()
        let scanner = ScannerManager {}
        let app = configure(scanner, sheets: sheets, decodeInvoice: { try await held.decode($0, else: decoded) })
        scanner.configure(
            app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()),
            settings: SettingsViewModel.shared, sheets: sheets
        )
        sheets.showSheet(.scanner)
        let firstScan = Task { await scanner.handleScan(firstURI, context: .main) }
        await fulfillment(of: [held.started(firstURI)], timeout: 2)

        sheets.hideSheet(reason: "Close the scanner")
        sheets.showSheet(.scanner)
        let secondScan = Task { await scanner.handleScan(secondURI, context: .main) }
        await fulfillment(of: [held.started(secondURI)], timeout: 2)

        // The first scan finishes while the second still decodes: the second keeps the lock.
        held.resume(firstURI, with: decoded)
        await firstScan.value
        await scanner.handleScan(paymentURI, context: .main)
        let nearbyWasTaken = await scanner.handleNearbyRequest(paymentURI, context: .main)
        XCTAssertEqual(held.decodedInputs, [firstURI, secondURI], "A scan on the same visit must wait for the second scan")
        XCTAssertFalse(nearbyWasTaken)

        held.resume(secondURI, with: decoded)
        await secondScan.value
        XCTAssertNotNil(app.scannedOnchainInvoice, "The second scan routes")

        // Once the second scan ends, the lock is free.
        sheets.hideSheet(reason: "Close the payment sheet")
        sheets.showSheet(.scanner)
        await scanner.handleScan(paymentURI, context: .main)
        XCTAssertEqual(held.decodedInputs, [firstURI, secondURI, paymentURI])
    }

    func testNfcErrorMessages() {
        XCTAssertEqual(NfcReadError.noPaymentRequest.message, t("other__nfc_error_text"))
        XCTAssertEqual(NfcReadError.multiplePaymentRequests.message, t("other__nfc_error_multiple"))
        XCTAssertEqual(NfcReadError.unavailable.message, t("other__nfc_error_unavailable"))
        XCTAssertEqual(NfcReadError.failed("Tag connection lost").message, t("other__nfc_error_read_failed"))
    }

    func testCancelledAndTimedOutNfcReadsAreSilent() {
        XCTAssertTrue(NfcReadError.cancelled.isSilent)
        XCTAssertTrue(NfcReadError.timedOut.isSilent)
        XCTAssertFalse(NfcReadError.noPaymentRequest.isSilent)
        XCTAssertFalse(NfcReadError.failed("x").isSilent)
    }
}

@MainActor
private final class FakeNfcReader: NfcPaymentReading {
    var isAvailable = true
    private let result: Result<String, NfcReadError>
    private(set) var alertMessages: [String] = []

    init(_ result: Result<String, NfcReadError>) {
        self.result = result
    }

    func readPaymentRequest(alertMessage: String) async throws -> String {
        alertMessages.append(alertMessage)
        return try result.get()
    }
}

/// Holds the decode of each input containing "held" until the test resumes it, like a slow LNURL lookup. Other inputs
/// decode at once.
@MainActor
private final class HeldDecoder {
    private(set) var decodedInputs: [String] = []
    private var expectations: [String: XCTestExpectation] = [:]
    private var continuations: [String: CheckedContinuation<BitkitCore.Scanner, Error>] = [:]

    func started(_ input: String) -> XCTestExpectation {
        if let expectation = expectations[input] {
            return expectation
        }
        let expectation = XCTestExpectation(description: "Decoding \(input) suspended")
        expectations[input] = expectation
        return expectation
    }

    func decode(_ input: String, else decoded: BitkitCore.Scanner) async throws -> BitkitCore.Scanner {
        decodedInputs.append(input)
        guard input.contains("held") else { return decoded }
        return try await withCheckedThrowingContinuation {
            continuations[input] = $0
            started(input).fulfill()
        }
    }

    func resume(_ input: String, with decoded: BitkitCore.Scanner) {
        continuations.removeValue(forKey: input)?.resume(returning: decoded)
    }
}

/// Holds the NFC read open until the test finishes it, like the system NFC sheet waiting for a tag.
@MainActor
private final class HeldNfcReader: NfcPaymentReading {
    var isAvailable = true
    let started = XCTestExpectation(description: "NFC read open")
    private var continuation: CheckedContinuation<String, Error>?

    func readPaymentRequest(alertMessage _: String) async throws -> String {
        try await withCheckedThrowingContinuation {
            continuation = $0
            started.fulfill()
        }
    }

    func finish(_ result: Result<String, NfcReadError>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}
