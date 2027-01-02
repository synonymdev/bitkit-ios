@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

/// Where a contact's payment goes for the amount the user entered, and the review once the contact changed that.
@MainActor
final class PaykitContactPreviewTests: XCTestCase {
    private let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
    private let otherAddress = "bcrt1qg7ns03apr9xn4w7r29l8dczgqrwmg27w8sq9fn"
    private let host = AnsweringHost()
    private var app: AppViewModel!

    override func setUp() {
        super.setUp()
        app = AppViewModel()
    }

    func testTheReviewAsksForTheEnteredAmountOnce() async throws {
        open([way(.onchain, address, sats: 1)])
        host.contactAnswer = { [way = way(.onchain, address, sats: 1500)] _, _ in [way] }

        let isUnchanged = try await preview(1500)
        _ = try await preview(1500)

        XCTAssertTrue(isUnchanged)
        XCTAssertEqual(app.paykitDestination?.units, 1500)
        XCTAssertEqual(host.contactAsks, [.init(amount: PaykitBitcoin.amount(sats: 1500), isEntered: true, isPublic: false)])

        _ = try await preview(1500, again: true)
        _ = try await preview(1600)
        XCTAssertEqual(host.contactAsks.count, 3, "A changed destination and another amount are asked for again")
    }

    func testAPublicPaymentStaysPublicOnlyWhileTheContactSharedNoDetailsOfItsOwn() async throws {
        let shared = OSAllocatedUnfairLock(initialState: false)
        open([way(.onchain, address, sats: 1, isPublic: true)])
        let own = way(.onchain, otherAddress, sats: 1500)
        let listed = way(.onchain, address, sats: 1500, isPublic: true)
        host.contactAnswer = { _, isPublic in
            guard isPublic || shared.withLock({ $0 }) else { throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")) }
            return isPublic ? [listed] : [own]
        }

        var isUnchanged = try await preview(1500)
        XCTAssertTrue(isUnchanged)
        XCTAssertEqual(app.paykitDestination?.isPublic, true)
        XCTAssertEqual(host.contactAsks.map(\.isPublic), [false, true])

        shared.withLock { $0 = true }
        isUnchanged = try await preview(1500, again: true)
        XCTAssertFalse(isUnchanged)
        XCTAssertEqual(app.paykitDestination?.isPublic, false)
        XCTAssertEqual(app.paykitDestination?.value, otherAddress)
        XCTAssertEqual(host.contactAsks.map(\.isPublic), [false, true, false])
    }

    func testAPubkySavedOnTheWayToTheReviewIsNoLongerPaidAtItsPublicDetails() async throws {
        open([way(.onchain, address, sats: 1, isPublic: true)])
        host.contacts = try [XCTUnwrap(app.contactPaymentContext).publicKey]
        host.contactAnswer = { [listed = way(.onchain, address, sats: 1500, isPublic: true)] _, isPublic in
            guard isPublic else { throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")) }
            return [listed]
        }

        do {
            _ = try await preview(1500)
            XCTFail("A saved contact is paid at its own details")
        } catch {
            XCTAssertEqual(
                error as? PaykitSendRefused,
                PaykitSendRefused(reason: "waiting_for_list", message: t("contacts__pay_private_link_pending"))
            )
        }
        XCTAssertEqual(host.contactAsks.map(\.isPublic), [false])
    }

    func testAReviewWithoutAnAnswerSaysNothingAboutTheContact() async throws {
        open([way(.onchain, address, sats: 1)])
        host.isReadable = false
        host.contactAnswer = { _, _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")) }

        do {
            _ = try await preview(1500)
            XCTFail("Paykit gave no details")
        } catch {
            XCTAssertEqual(error as? PaykitSendRefused, .noAnswer)
            XCTAssertEqual(AppViewModel.toastDescription(for: error), t("wallet__payment_request_identity_unconfirmed"))
        }
    }

    func testAPaymentToAContactsOwnDetailsTurnsPublicOnlyOnceItsAppsSendNoLists() async throws {
        let listed = way(.onchain, otherAddress, sats: 1500, isPublic: true)
        for isSaved in [true, false] {
            for code in ["waiting_for_list", "no_destination", "no_private_lists", nil] {
                let name = "\(code ?? "an empty answer") saved=\(isSaved)"
                open([way(.onchain, address, sats: 1)])
                host.contacts = try isSaved ? [XCTUnwrap(app.contactPaymentContext).publicKey] : []
                host.contactAsks = []
                host.contactAnswer = { _, isPublic in
                    if isPublic {
                        return [listed]
                    }
                    guard let code else { return [] }
                    throw WalletError.Permanent(failure: PaykitFakeFailure(code: code))
                }

                do {
                    _ = try await preview(1500, again: true)
                    XCTAssertTrue(code == nil || code == "no_private_lists", name)
                } catch let refused as PaykitSendRefused {
                    XCTAssertEqual(refused.reason, code, name)
                }

                let isPublic = code == "no_private_lists"
                XCTAssertEqual(host.contactAsks.map(\.isPublic), isPublic ? [false, true] : [false], name)
                XCTAssertEqual(app.paykitDestination?.isPublic == true, isPublic, name)
            }
        }
    }

    func testARequestKeepsThePriceItNamed() async throws {
        let request = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open,
                held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "payee"
        )
        app.contactPaymentContext = ContactPaymentContext(
            publicKey: "payee", incomingPaymentRequest: request, destinations: [way(.onchain, address, sats: 1500)]
        )

        let isUnchanged = try await preview(4000, again: true)

        XCTAssertTrue(isUnchanged)
        XCTAssertEqual(app.paykitDestination?.units, 1500)
        XCTAssertEqual(host.contactAsks, [])
    }

    func testAReplacedAddressIsShownInPlaceOfTheOldOne() async throws {
        let endpoint = PaykitEndpoint(methodId: PaykitDestinationKind.onchain.testEndpoint, value: address)
        let leg = ServiceRouteLeg(
            service: SparkManager.routeService, endpoint: endpoint, delivered: .sats(1500), debit: .sats(1700), atomicity: "trusted",
            validUntilUnix: .max
        )
        open([way(.onchain, address, sats: 1500)])
        app.selectedWalletToPayFrom = .lightning
        app.paykitRoute = PaykitRouteUi(endpoints: [endpoint], offersSparkLeg: true, serviceLeg: leg)
        host.contactAnswer = { [way = way(.onchain, otherAddress, sats: 1500)] _, _ in [way] }

        let isUnchanged = try await preview(1500, again: true)

        XCTAssertFalse(isUnchanged)
        XCTAssertEqual(app.scannedOnchainInvoice?.address, otherAddress)
        XCTAssertEqual(app.paykitDestination?.value, otherAddress)
        XCTAssertNil(app.paykitRoute?.serviceLeg, "The service's quote was for the old address")
        XCTAssertEqual(app.paykitRoute?.endpoints.map(\.value), [otherAddress])
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning, "Spark still reaches an address")
    }

    func testAContactThatDroppedItsInvoiceIsPaidFromSavings() async throws {
        open([way(.bolt11, "invoice", sats: 1), way(.onchain, address, sats: 1)])
        app.scannedLightningInvoice = invoice("invoice")
        app.selectedWalletToPayFrom = .lightning
        host.contactAnswer = { [way = way(.onchain, address, sats: 1500)] _, _ in [way] }

        let isUnchanged = try await preview(1500)

        XCTAssertFalse(isUnchanged)
        XCTAssertNil(app.scannedLightningInvoice)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        XCTAssertEqual(app.paykitDestination?.value, address)
    }

    func testAnInvoiceReplacedByAnLnurlOrTheOtherWayRoundIsStillPaidFromSpending() async throws {
        for (kind, payload, other, replacement) in [
            (PaykitDestinationKind.bolt11, "invoice", PaykitDestinationKind.lnurl, "lnurl-a"), (.lnurl, "lnurl-a", .bolt11, "invoice"),
        ] {
            open([way(kind, payload, sats: 1), way(.onchain, address, sats: 1)])
            app.scannedLightningInvoice = kind == .bolt11 ? invoice(payload) : nil
            app.lnurlPayData = kind == .lnurl ? lnurl(minimumSats: 1, uri: payload) : nil
            app.selectedWalletToPayFrom = .lightning
            host.contactAnswer = { [ways = [way(other, replacement, sats: 1500), way(.onchain, address, sats: 1500)]] _, _ in ways }

            let isUnchanged = try await preview(1500)

            XCTAssertFalse(isUnchanged)
            XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
            XCTAssertEqual(app.scannedLightningInvoice?.bolt11, other == .bolt11 ? replacement : nil)
            XCTAssertEqual(app.lnurlPayData?.uri, other == .lnurl ? replacement : nil)
            XCTAssertEqual(app.paykitDestination?.payload, replacement)
        }
    }

    func testAContactThatOffersNoneOfTheShownDetailsIsPaidAtTheOnesItHasNow() async throws {
        open([way(.onchain, address, sats: 1)])
        host.contactAnswer = { [way = way(.bolt11, "invoice", sats: 1500)] _, _ in [way] }

        let isUnchanged = try await preview(1500)

        XCTAssertFalse(isUnchanged)
        XCTAssertNil(app.scannedOnchainInvoice)
        XCTAssertEqual(app.scannedLightningInvoice?.bolt11, "invoice")
        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
    }

    func testAnLnurlThatRefusesTheAmountStaysToNameItsLimitsButIsNotPaid() async throws {
        open([way(.lnurl, "lnurl", sats: 1), way(.onchain, address, sats: 1)])
        app.lnurlPayData = lnurl(minimumSats: 2000)
        app.selectedWalletToPayFrom = .lightning
        host.contactAnswer = { [way = way(.onchain, address, sats: 1500)] _, _ in [way] }

        _ = try await preview(1500)

        XCTAssertEqual(app.lnurlPayData?.minSendableSat, 2000)
        XCTAssertFalse(app.validateRoutedLnurlAmount(amountSats: 1500))
        XCTAssertNil(app.paykitDestination(for: .lnurl))
        XCTAssertEqual(app.paykitDestination(for: .onchain)?.units, 1500)
    }

    func testTheLnurlShownIsTheOnePaidWhenTheContactListsAnotherBeforeIt() async throws {
        open([way(.lnurl, "lnurl-b", sats: 1)])
        app.lnurlPayData = lnurl(minimumSats: 1, uri: "lnurl-b")
        app.selectedWalletToPayFrom = .lightning
        host.contactAnswer = { [ways = [way(.lnurl, "lnurl-a", sats: 1500), way(.lnurl, "lnurl-b", sats: 1500)]] _, _ in ways }

        let isUnchanged = try await preview(1500)

        XCTAssertTrue(isUnchanged)
        XCTAssertEqual(app.lnurlPayData?.uri, "lnurl-b")
        let context = try XCTUnwrap(app.contactPaymentContext)
        let plan = try PaykitSend(context: context).plan(lnurlSats: 1500, comment: "For B", tags: [])
        XCTAssertEqual(plan.destination?.payload, "lnurl-b")
    }

    func testAReplacedLnurlIsPaidAtTheOneShownInItsPlace() async throws {
        open([way(.lnurl, "lnurl-b", sats: 1)])
        app.lnurlPayData = lnurl(minimumSats: 1, uri: "lnurl-b")
        app.selectedWalletToPayFrom = .lightning
        // The first one listed doesn't open as an LNURL to pay.
        host.contactAnswer = { [ways = [way(.lnurl, address, sats: 1500), way(.lnurl, "lnurl-c", sats: 1500)]] _, _ in ways }

        let isUnchanged = try await preview(1500)

        XCTAssertFalse(isUnchanged)
        XCTAssertEqual(app.lnurlPayData?.uri, "lnurl-c")
        XCTAssertEqual(app.paykitDestination(for: .lnurl)?.payload, "lnurl-c")
    }

    func testWhatIsShownIsWhatIsPaidWhenTheContactListsTwoOfAKindFromTheStart() async throws {
        app = AppViewModel(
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
                decodeInvoice: decoded,
                canRouteThroughSpark: { true }
            )
        )
        func ways(_ sats: UInt64) -> [PaykitDestination] {
            [
                way(.lnurl, "lnurl-a", sats: sats), way(.lnurl, "lnurl-b", sats: sats),
                way(.bolt11, "invoice-a", sats: sats), way(.bolt11, "invoice-b", sats: sats),
                way(.onchain, address, sats: sats), way(.onchain, otherAddress, sats: sats),
            ]
        }
        let opened = ContactPaymentContext(publicKey: "contact", destinations: ways(1))
        XCTAssertTrue(app.claimContactPaymentContext(opened))
        try await app.handleScannedData("lnurl-a", claimedContactPaymentContext: opened)
        host.contactAnswer = { [answer = ways(1500)] _, _ in answer }

        for step in ["opened", "previewed"] {
            let shown = try XCTUnwrap(app.lnurlPayData?.uri)
            let context = try XCTUnwrap(app.contactPaymentContext)
            XCTAssertEqual(context.destination(.lnurl)?.payload, shown, step)
            XCTAssertEqual(app.paykitDestination(for: .bolt11)?.payload, try XCTUnwrap(app.scannedLightningInvoice?.bolt11), step)
            XCTAssertEqual(app.paykitDestination(for: .onchain)?.payload, try XCTUnwrap(app.scannedOnchainInvoice?.address), step)
            if step == "previewed" {
                let plan = try PaykitSend(context: context).plan(lnurlSats: 1500, comment: "For the one shown", tags: [])
                XCTAssertEqual(plan.destination?.payload, shown)
            }
            _ = try await preview(1500)
        }
    }

    func testAnLnurlReplacedWhileItRefusedTheAmountIsNotShownForTheOnePaid() async throws {
        open([way(.lnurl, "lnurl-b", sats: 1), way(.onchain, address, sats: 1)])
        app.lnurlPayData = lnurl(minimumSats: 2000, uri: "lnurl-b")
        app.selectedWalletToPayFrom = .lightning
        host.contactAnswer = { [ways = [way(.lnurl, "lnurl-c", sats: 1500), way(.onchain, address, sats: 1500)]] _, _ in ways }
        _ = try await preview(1500)
        XCTAssertEqual(app.lnurlPayData?.uri, "lnurl-b", "It stays to name its limits")

        host.contactAnswer = { [ways = [way(.lnurl, "lnurl-c", sats: 2500), way(.onchain, address, sats: 2500)]] _, _ in ways }
        _ = try await preview(2500)

        let shown = try XCTUnwrap(app.lnurlPayData?.uri)
        let context = try XCTUnwrap(app.contactPaymentContext)
        let plan = try PaykitSend(context: context).plan(lnurlSats: 2500, comment: "For the one shown", tags: [])
        XCTAssertEqual(plan.destination?.payload, shown)
    }

    func testAContactThatReplacedItsLnurlByAnAddressIsPaidThereFromTheAmount() async throws {
        open([way(.lnurl, "lnurl-b", sats: 1)])
        app.lnurlPayData = lnurl(minimumSats: 1, uri: "lnurl-b")
        app.selectedWalletToPayFrom = .lightning
        host.contactAnswer = { [way = way(.onchain, address, sats: 1500)] _, _ in [way] }

        _ = try await preview(1500)

        XCTAssertNil(app.lnurlPayData)
        XCTAssertEqual(app.selectedWalletToPayFrom, .onchain)
        let currency = CurrencyViewModel(currencyService: OfflineCurrencyService())
        XCTAssertEqual(SendSheet.routeWithoutLnurl(app: app, currency: currency, settings: .shared), .amount)

        app.resetSendState()
        XCTAssertNil(SendSheet.routeWithoutLnurl(app: app, currency: currency, settings: .shared), "Nothing is left to pay")
    }

    func testADestinationThatCameDuringTheWarningsOrTheAuthenticationIsNotPaid() async throws {
        let cases: [(shown: PaykitDestination, now: PaykitDestination)] = [
            (way(.onchain, address, sats: 1), way(.onchain, otherAddress, sats: 1500)),
            (way(.onchain, address, sats: 1), way(.bolt11, "invoice", sats: 1500)),
            (way(.lnurl, "lnurl-a", sats: 1), way(.lnurl, "lnurl-b", sats: 1500)),
            (way(.lnurl, "lnurl-a", sats: 1), way(.onchain, address, sats: 1500)),
        ]
        for (shown, now) in cases {
            open([shown])
            if shown.kind == .lnurl {
                app.lnurlPayData = lnurl(minimumSats: 1, uri: shown.payload)
                app.selectedWalletToPayFrom = .lightning
            }
            let reviewed = try XCTUnwrap(app.paykitDestination)

            host.contactAnswer = { _, _ in [now] }
            _ = try await preview(1500)

            XCTAssertThrowsError(try app.ensurePaysReviewed(reviewed, of: app.sendStateGeneration), "\(shown.payload) \(now.payload)") {
                XCTAssertTrue($0 is CancellationError, "It resets the swipe, and the one now shown gets its own")
            }
            XCTAssertNoThrow(try app.ensurePaysReviewed(app.paykitDestination, of: app.sendStateGeneration))
        }
    }

    func testTheReviewedDestinationIsPaidOnceItHasThePriceOfTheAmount() async throws {
        open([way(.onchain, address, sats: 1)])
        let reviewed = app.paykitDestination
        host.contactAnswer = { [way = way(.onchain, address, sats: 1500)] _, _ in [way] }

        _ = try await preview(1500)

        XCTAssertNoThrow(try app.ensurePaysReviewed(reviewed, of: app.sendStateGeneration))
        app.resetSendState()
        XCTAssertNoThrow(try app.ensurePaysReviewed(app.paykitDestination, of: app.sendStateGeneration), "A payment to no contact")
    }

    func testAPaymentThatReplacedTheReviewedOneIsNotPaid() {
        for hasContact in [true, false] {
            open([way(.onchain, address, sats: 1)])
            if !hasContact {
                app.contactPaymentContext = nil
            }
            let (reviewed, generation) = (app.paykitDestination, app.sendStateGeneration)
            XCTAssertNoThrow(try app.ensurePaysReviewed(reviewed, of: generation))

            app.resetSendState()
            open([way(.onchain, address, sats: 1)])
            if !hasContact {
                app.contactPaymentContext = nil
            }

            XCTAssertThrowsError(try app.ensurePaysReviewed(reviewed, of: generation), "Contact: \(hasContact)") {
                XCTAssertTrue($0 is CancellationError)
            }
        }
    }

    func testASwipeIsForNothingUntilTheLinkThatTookSendOverIsDecoded() async throws {
        let decoding = expectation(description: "The link is being decoded")
        var decoded: CheckedContinuation<BitkitCore.Scanner, Never>?
        let app = AppViewModel(
            sheetViewModel: SheetViewModel(),
            navigationViewModel: NavigationViewModel(),
            scanPaymentOperations: ScanPaymentOperations(
                state: {
                    ScanPaymentState(
                        isNodeRunning: true, spendableOnchainBalanceSats: 1_000_000, totalLightningBalanceSats: 0,
                        hasChannels: false, hasUsableChannels: false
                    )
                },
                canSendLightning: { _ in false },
                decodeInvoice: { _ in
                    await withCheckedContinuation {
                        decoded = $0
                        decoding.fulfill()
                    }
                }
            )
        )
        let invoice = OnChainInvoice(address: address, amountSatoshis: 1500, label: nil, message: nil, params: nil)
        app.scannedOnchainInvoice = invoice
        XCTAssertEqual(app.reviewedSendGeneration(ownsSend: true), app.sendStateGeneration)

        let link = Task { try await app.handleDeepLinkData("bitcoin:\(otherAddress)?amount=0.00001500") }
        await fulfillment(of: [decoding], timeout: 3)
        XCTAssertNil(app.reviewedSendGeneration(ownsSend: true), "Nothing is shown to swipe for, and the link still waits for its review")

        try XCTUnwrap(decoded).resume(returning: .onChain(invoice: invoice))
        try await link.value
        XCTAssertEqual(app.reviewedSendGeneration(ownsSend: true), app.sendStateGeneration)
    }

    /// The review before the link stays until the link's opens, over the link's address and its own amount.
    func testAReviewThatSlidesOutForALinkTakesNoSwipe() async throws {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let stores = PaykitStoreBackups(directory: FileManager.default.temporaryDirectory)
        let sheets = SheetViewModel(allowsWalletWork: { true }, paykitStores: stores)
        let wallet = WalletViewModel()
        let link = OnChainInvoice(address: otherAddress, amountSatoshis: 5000, label: nil, message: nil, params: nil)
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
        app.scannedOnchainInvoice = OnChainInvoice(address: address, amountSatoshis: 2000, label: nil, message: nil, params: nil)
        wallet.sendAmountSats = 2000
        sheets.showSheet(.send, data: SendConfig(view: .confirm))
        func reviewed(by sheet: SheetConfiguration) -> UUID? {
            app.reviewedSendGeneration(ownsSend: sheet.sendState?.ownsSendState(of: app, presentationID: sheet.presentationID) == true)
        }
        let review = try XCTUnwrap(sheets.activeSheetConfiguration)
        XCTAssertEqual(reviewed(by: review), app.sendStateGeneration)

        // The second link opens while the review still slides out for the first.
        for link in 1 ... 2 {
            try await app.handleDeepLinkData("bitcoin:\(otherAddress)?amount=0.00005")
            XCTAssertNil(reviewed(by: review), "Link \(link) is decoded, and its review doesn't open yet")
            PaymentNavigationHelper.openPaymentSheet(
                app: app, currency: CurrencyViewModel(currencyService: OfflineCurrencyService()), settings: .shared, sheetViewModel: sheets
            )
            XCTAssertEqual(app.scannedOnchainInvoice?.address, otherAddress)
            XCTAssertEqual(wallet.sendAmountSats, 2000)
            XCTAssertNil(reviewed(by: review), "It would pay the address of link \(link) with the 2,000 sats of the review before")
        }

        await eventually("the link's review opens") { sheets.activeSheetConfiguration != nil }
        let linkReview = try XCTUnwrap(sheets.activeSheetConfiguration)
        XCTAssertEqual(reviewed(by: linkReview), app.sendStateGeneration)
    }

    func testAHardwareWalletIsNoLongerTheSourceOnceTheContactTakesOnlyLightning() async throws {
        let hwSend = HwSendCoordinator(walletId: "hw", retainedSends: .inMemory())
        open([way(.onchain, address, sats: 1)])
        host.contactAnswer = { [way = way(.onchain, otherAddress, sats: 1500)] _, _ in [way] }
        _ = try await preview(1500, hwSend: hwSend)
        XCTAssertEqual(hwSend.walletId, "hw", "It pays any address")

        host.contactAnswer = { [way = way(.bolt11, "invoice", sats: 1600)] _, _ in [way] }
        _ = try await preview(1600, hwSend: hwSend)

        XCTAssertEqual(app.selectedWalletToPayFrom, .lightning)
        XCTAssertFalse(hwSend.isActive)
    }

    func testUsdtIsAskedForByItselfAndLeavesTheBitcoinDetails() async throws {
        open([way(.onchain, address, sats: 1), usdt("0x1111111111111111111111111111111111111111", units: 1)])
        app.paykitUsesUsdt = true
        host.contactAnswer = { [way = usdt("0x2222222222222222222222222222222222222222", units: 2_000_000)] _, _ in [way] }

        let isUnchanged = try await app.previewContactPayment(PaykitAmount(asset: .usdt, atomic: 2_000_000), host: host, decodeInvoice: decoded)

        XCTAssertFalse(isUnchanged)
        XCTAssertEqual(host.contactAsks.map(\.amount), [PaykitUsdt.amount(units: 2_000_000)])
        XCTAssertEqual(app.paykitDestination?.units, 2_000_000)
        XCTAssertEqual(app.paykitDestination(for: .onchain)?.value, address)
        XCTAssertEqual(app.scannedOnchainInvoice?.address, address)
    }

    func testARefusedPreviewLeavesTheReviewAndSaysWhy() async throws {
        let refusals: [(error: WalletError, thrown: PaykitSendRefused?, told: String)] = [
            (
                .RetryLater(failure: PaykitFakeFailure(code: "transport")),
                PaykitSendRefused(reason: "transport", message: t("other__try_again")), t("other__try_again")
            ),
            (.Recovery(failure: PaykitFakeFailure(code: "paused")), nil, t("subscriptions__phone_paused_description")),
        ]
        for (refusal, thrown, told) in refusals {
            open([way(.onchain, address, sats: 1)])
            let shown = app.contactPaymentContext
            host.contactAnswer = { _, _ in throw refusal }

            do {
                _ = try await preview(1500)
                XCTFail("Nothing says where this amount goes: \(refusal)")
            } catch {
                XCTAssertEqual(error as? PaykitSendRefused, thrown, "\(refusal)")
                XCTAssertEqual(AppViewModel.toastDescription(for: error), told, "\(refusal)")
            }
            XCTAssertEqual(app.contactPaymentContext, shown, "\(refusal)")
            XCTAssertEqual(app.scannedOnchainInvoice?.address, address, "\(refusal)")
        }
    }

    func testAnAnswerForASendThatWasReplacedIsDropped() async throws {
        open([way(.onchain, address, sats: 1)])
        host.contactAnswer = { [app = app!, way = way(.onchain, otherAddress, sats: 1500)] _, _ in
            DispatchQueue.main.sync { MainActor.assumeIsolated { app.resetSendState() } }
            return [way]
        }

        do {
            _ = try await preview(1500)
            XCTFail("The send is gone")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertNil(app.contactPaymentContext)
        XCTAssertNil(app.scannedOnchainInvoice)
    }

    /// What it asked for may be paid by now, so nothing is told of a lookup that the screen no longer waits for.
    func testAFailureOfALookupNobodyWaitsForSaysNothing() async throws {
        for isReplaced in [true, false] {
            open([way(.onchain, address, sats: 1)])
            host.contactAnswer = { _, _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")) }
            host.duringContactAsk = { [app = app!] in
                if isReplaced {
                    app.resetSendState()
                } else {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }

            do {
                _ = try await Task { try await self.preview(1500) }.value
                XCTFail("It didn't fail")
            } catch {
                XCTAssertTrue(error is CancellationError, "replaced: \(isReplaced), \(error)")
            }
        }
    }

    func testNewDetailsWithoutAnAnswerLeaveTheReviewAsItIs() async throws {
        open([way(.bolt11, "invoice", sats: 1)])
        app.scannedLightningInvoice = invoice("invoice")
        host.contactAnswer = { _, _ in [self.way(.lnurl, "lnurl1", sats: 1500)] }

        do {
            _ = try await app.previewContactPayment(PaykitAmount(asset: .btc, atomic: 1500), host: host, detailsLimit: .milliseconds(50)) { value in
                try await Task { try await Task.sleep(for: .seconds(10)) }.value
                return try await self.decoded(value)
            }
            XCTFail("Its service gives no answer")
        } catch {
            XCTAssertEqual(error as? PaykitSendRefused, .noAnswer)
        }

        XCTAssertEqual(app.scannedLightningInvoice?.bolt11, "invoice")
        XCTAssertNil(app.lnurlPayData)
    }

    func testTheNewReviewTakesThePlaceOfTheOneThatWasApproved() {
        let usdt = SendRoute.usdt(recipient: "old", amount: "2")
        let newUsdt = SendRoute.usdt(recipient: "new", amount: "2")
        let sign = SendRoute.hardwareSign(.init(address: "bcrt1q", sats: 1, satsPerVbyte: nil, contact: nil, destination: nil, tags: []))
        let cases: [(root: SendRoute, path: [SendRoute], route: SendRoute, newRoot: SendRoute, newPath: [SendRoute])] = [
            (.amount, [.confirm], .confirm, .amount, [.confirm]),
            (.options, [.contact, .amount, .confirm, sign], .confirm, .options, [.contact, .amount, .confirm]),
            (.options, [.contact, .amount, .confirm], .amount, .options, [.contact, .amount]),
            (.amount, [.lnurlPayConfirm], .amount, .amount, []),
            (.lnurlPayAmount, [.lnurlPayConfirm], .lnurlPayConfirm, .lnurlPayAmount, [.lnurlPayConfirm]),
            (.lnurlPayAmount, [.lnurlPayConfirm], .amount, .amount, []),
            (.lnurlPayAmount, [], .amount, .amount, []),
            (.options, [.contact, .lnurlPayAmount], .amount, .options, [.contact, .amount]),
            (.confirm, [], .confirm, .confirm, []),
            (.confirm, [sign], .confirm, .confirm, []),
            (.lnurlPayConfirm, [], .confirm, .confirm, []),
            (.amount, [usdt], newUsdt, .amount, [newUsdt]),
        ]
        for (root, path, route, newRoot, newPath) in cases {
            let next = PaymentNavigationHelper.replacingReview(in: path, root: root, with: route)
            XCTAssertEqual(next.root, newRoot, "\(root) \(path) \(route)")
            XCTAssertEqual(next.path, newPath, "\(root) \(path) \(route)")
        }
    }

    /// What failed is nothing to tell the identity that signs in next.
    func testAPreviewThatFailsAfterASignOutSaysNothing() async throws {
        let failures: [Error] = [
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")), PaykitRequestsError.walletUnavailable,
        ]
        for failure in failures {
            for leaves in [false, true] {
                open([way(.onchain, address, sats: 1)])
                host.contactAnswer = { _, _ in throw failure }
                host.duringContactAsk = {
                    if leaves {
                        ToastWindowManager.shared.removePaymentToasts()
                    }
                }

                do {
                    _ = try await preview(1500)
                    XCTFail("It didn't fail")
                } catch {
                    XCTAssertEqual(error is CancellationError, leaves, "\(failure), signed out: \(leaves), \(error)")
                }
            }
        }
    }

    /// Nor what the new details of the contact are decoded to, or fail with.
    func testDetailsDecodedAfterASignOutChangeNothing() async throws {
        for fails in [false, true] {
            for leaves in [false, true] {
                let name = "signed out: \(leaves), fails: \(fails)"
                open([way(.bolt11, "invoice", sats: 1)])
                app.scannedLightningInvoice = invoice("invoice")
                host.contactAnswer = { _, _ in [self.way(.lnurl, "lnurl1", sats: 1500)] }

                do {
                    _ = try await app.previewContactPayment(PaykitAmount(asset: .btc, atomic: 1500), host: host) { value in
                        if leaves {
                            ToastWindowManager.shared.removePaymentToasts()
                        }
                        if fails {
                            throw URLError(.timedOut)
                        }
                        return try await self.decoded(value)
                    }
                    XCTAssertFalse(leaves || fails, name)
                } catch {
                    XCTAssertEqual(error is CancellationError, leaves, "\(name), \(error)")
                }

                XCTAssertEqual(app.lnurlPayData != nil, !leaves && !fails, name)
            }
        }
    }

    // MARK: Helpers

    private func open(_ destinations: [PaykitDestination]) {
        app.resetSendState()
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact", destinations: destinations)
        if let onchain = destinations.first(where: { $0.kind == .onchain }) {
            app.scannedOnchainInvoice = onchainInvoice(onchain.value)
        }
    }

    private func preview(_ sats: UInt64, again: Bool = false, hwSend: HwSendCoordinator? = nil) async throws -> Bool {
        try await app.previewContactPayment(
            PaykitAmount(asset: .btc, atomic: sats), again: again, hwSend: hwSend, host: host, decodeInvoice: decoded
        )
    }

    private func decoded(_ value: String) async throws -> BitkitCore.Scanner {
        switch value {
        case let bolt11 where bolt11.hasPrefix("invoice"): .lightning(invoice: invoice(bolt11))
        case let uri where uri.hasPrefix("lnurl"): .lnurlPay(data: lnurl(minimumSats: 1, uri: uri))
        default: .onChain(invoice: onchainInvoice(value))
        }
    }

    private func onchainInvoice(_ address: String) -> OnChainInvoice {
        OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil)
    }

    private func invoice(_ bolt11: String) -> LightningInvoice {
        LightningInvoice(
            bolt11: bolt11, paymentHash: Data([1]), amountSatoshis: 0, timestampSeconds: 1, expirySeconds: 3600, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
    }

    private func lnurl(minimumSats: UInt64, uri: String = "lnurl") -> LnurlPayData {
        LnurlPayData(
            uri: uri, callback: "https://example.com/callback", minSendable: minimumSats * 1000, maxSendable: 100_000_000,
            metadataStr: "[]", commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
        )
    }

    private func way(_ kind: PaykitDestinationKind, _ payload: String, sats: UInt64, isPublic: Bool = false) -> PaykitDestination {
        PaykitDestination(
            appId: Data([4]), endpoint: kind.testEndpoint, payload: payload, payloadHash: Data(payload.utf8),
            amount: PaykitBitcoin.amount(sats: sats), isPublic: isPublic
        )
    }

    private func usdt(_ address: String, units: UInt64) -> PaykitDestination {
        PaykitDestination(
            appId: Data([4]), endpoint: PaykitUsdt.identifier, payload: address, payloadHash: Data(address.utf8),
            amount: PaykitUsdt.amount(units: units)
        )
    }
}

private extension PaykitDestinationKind {
    var testEndpoint: String {
        switch self {
        case .bolt11: PaykitBitcoin.lightningBolt11
        case .lnurl: PaykitBitcoin.lightningLnurl
        case .onchain: "btc-regtest-p2wpkh"
        case .usdt: PaykitUsdt.identifier
        }
    }
}
