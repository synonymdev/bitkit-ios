@testable import Bitkit
import BitkitCore
import LDKNode
import os
import Paykit
import XCTest

/// What Send does with a payment of a request or to a contact: what it asks Paykit to pay, and where it goes with the answer.
@MainActor
final class PaykitSendTests: XCTestCase {
    private let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
    private let paymentHash = String(repeating: "aa", count: 32)
    private let txid = String(repeating: "ab", count: 32)

    private var suite: String!
    private var defaults: UserDefaults!
    private var sends: PaykitRailOnchainSends!
    private var journal: MemoryAttemptStore!
    private let notices = OSAllocatedUnfairLock(initialState: [PaykitAppOutcomeEffects.Notice]())
    private let host = AnsweringHost()

    override func setUpWithError() throws {
        try super.setUpWithError()
        suite = "PaykitSendTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        sends = PaykitRailOnchainSends(defaults: defaults)
        journal = MemoryAttemptStore()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // MARK: Where Send goes

    func testAPaymentThatMayHaveGoneOutShowsThePendingScreenWithoutPayOrRetry() async throws {
        try sends.save("a1", PaykitRailOnchainSend(route: .savings, address: address, sats: 1500, startedAt: 1))
        try journal.save([savingsSend(status: .rejected)])
        let unanswered: [(PaykitPayResult, PaykitMethodAttempt?)] = [
            (.unknown, attempt(.onchain)), (.unknown, nil), (.mayBePaid, nil), (.outcome(.pending(attemptId: "a1")), nil),
            (.outcome(.uncertain(attemptId: "a1")), nil),
        ]

        for context in [request, contact] {
            for (result, attempt) in unanswered {
                let send = send(context)
                let payment = PaykitPayment(result: result, attempt: attempt)

                XCTAssertNil(send.failure(payment), "\(result)")
                let route = await send.route(after: payment)
                XCTAssertEqual(route, .unclearPending, "\(result)")
            }
        }
    }

    func testOnlyAPaymentThatSentNothingCanBeTriedAgain() async {
        var failed = attempt(.lightning)
        failed.state = .failed
        failed.failureReason = PaykitPaymentRefusal.routeNotFound.rawValue

        for context in [request, contact] {
            for payment in [
                PaykitPayment(result: .refused(code: "blocked"), attempt: nil),
                PaykitPayment(result: .outcome(.failed(attemptId: "a1", reason: "no route")), attempt: failed),
            ] {
                let route = await send(context).route(after: payment)
                guard case let .failure(failure) = route else { return XCTFail("\(payment.result) opened \(route)") }
                XCTAssertEqual(failure.retryRoute, .confirm)
                XCTAssertEqual(failure.incomingPaymentRequestId, context.incomingPaymentRequest?.id)
                XCTAssertNotNil(failure.message)
            }
        }
    }

    func testAnOpenPaymentIsFollowedOnTheRailThatHasIt() async throws {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        let savings = savingsSend(status: .unknown)
        try journal.save([savings])
        let open: [(PaykitRailOnchainSend?, PaykitMethodAttempt, SendRoute)] = [
            (nil, attempt(.lightning), .pending(paymentHash: paymentHash, retryRoute: .confirm, paymentRequest: "lnbcrt1")),
            (
                PaykitRailOnchainSend(route: .savings, address: address, sats: 1500, startedAt: 1, candidateTxid: txid), attempt(.onchain),
                .onchainOperationPending(OnchainSendPendingContext(attemptId: savings.id, walletId: savings.walletId, txid: txid))
            ),
            (
                PaykitRailOnchainSend(route: .spark, address: address, sats: 1500, startedAt: 1), attempt(.onchain),
                .sparkWithdrawalPending(SparkWithdrawalAttempt(address: address, amountSats: 1500))
            ),
            (
                PaykitRailOnchainSend(route: .swap, address: address, sats: 1500, startedAt: 1, holdHash: paymentHash), attempt(.onchain),
                .pending(paymentHash: paymentHash, retryRoute: .amount, paymentRequest: nil)
            ),
            (
                PaykitRailOnchainSend(route: .signed, address: address, sats: 1500, startedAt: 1), attempt(.onchain, signed: signed),
                .hardwarePending(attemptId: "a1", walletId: signed.walletId, transactionId: signed.txid)
            ),
        ]

        for (record, attempt, expected) in open {
            if let record {
                try sends.save("a1", record)
            }
            let route = await send(request).route(after: PaykitPayment(result: .outcome(.pending(attemptId: "a1")), attempt: attempt))
            XCTAssertEqual(route, expected)
        }
    }

    func testAPaymentHeldUpByAnEarlierSendShowsThatSend() async throws {
        let earlier = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil, address: "bcrt1qearlier",
            amountSats: 1000, isMaxAmount: false, status: .unknown, txid: txid
        )
        try journal.save([earlier])
        var refused = attempt(.onchain)
        refused.state = .failed
        refused.failureReason = PaykitPaymentRefusal.earlierSendOpen.rawValue

        let route = await send(request).route(after: PaykitPayment(result: .outcome(.failed(attemptId: "a1", reason: "refused")), attempt: refused))

        guard case let .onchainPending(context) = route else { return XCTFail("Opened \(route)") }
        XCTAssertEqual(context.attemptId, earlier.id)
    }

    func testAPaidPaymentOpensItsActivity() async {
        var paid = attempt(.onchain)
        paid.state = .paid
        paid.txid = txid

        let route = await send(contact).route(after: PaykitPayment(result: .outcome(.paid(attemptId: "a1", proofMessageId: nil)), attempt: paid))

        XCTAssertEqual(route, .success(paymentId: txid))
    }

    // MARK: What Send pays

    func testARequestIsPaidOnlyAtThePriceItNamed() throws {
        let destination = try XCTUnwrap(request.destination(.onchain))

        let plan = try send(request).plan(rail: .onchain, sats: 1500, destination: destination)
        XCTAssertEqual(plan.destination, destination)
        XCTAssertEqual(plan.amountSats, 1500)

        for (sats, destination) in [(1499, destination), (1500, nil)] as [(UInt64, PaykitDestination?)] {
            XCTAssertThrowsError(try send(request).plan(rail: .onchain, sats: sats, destination: destination)) {
                XCTAssertTrue($0 is PaykitSendRefused)
            }
        }
    }

    func testAContactIsPaidTheAmountTheUserEnteredAtTheEndpointShown() async throws {
        let destination = try XCTUnwrap(contact.destination(.onchain))
        host.answer = .success(PaykitPayment(result: .unknown, attempt: nil))

        let plan = try send(contact).plan(rail: .onchain, sats: 4000, destination: destination)
        _ = try await send(contact).pay(plan, isShown: { true })

        XCTAssertEqual(plan.destination?.payload, address)
        XCTAssertEqual(plan.destination?.units, 4000)
        XCTAssertEqual(host.paid.map(\.recipient), ["contact"])
        XCTAssertEqual(host.paid.map(\.plan), [plan])
    }

    func testAnLnurlIsPaidWithTheCommentAndTheTagsTheUserGaveIt() throws {
        let lnurl = PaykitDestination(
            appId: Data([4]), endpoint: PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz", payloadHash: Data([5]),
            amount: PaykitBitcoin.amount(sats: 1500)
        )
        let send = send(ContactPaymentContext(publicKey: "contact", destinations: [lnurl]))

        let plan = try send.plan(lnurlSats: 4000, comment: "Thanks", tags: ["Rent"])
        XCTAssertEqual(plan.rail, .lightning)
        XCTAssertEqual(plan.destination?.payload, "lnurl1xyz")
        XCTAssertEqual(plan.destination?.units, 4000)
        XCTAssertEqual(plan.lnurlComment, "Thanks")
        XCTAssertEqual(plan.tags, ["Rent"])
        XCTAssertNil(try send.plan(lnurlSats: 4000, comment: "", tags: []).lnurlComment)
    }

    func testTheAppSaysHowAPaymentEndedOnceItsScreenIsGone() async throws {
        host.answer = .success(PaykitPayment(result: .outcome(.paid(attemptId: "a1", proofMessageId: nil)), attempt: nil))
        let plan = try send(request).plan(rail: .onchain, sats: 1500, destination: request.destination(.onchain))

        let shown = try await send(request).pay(plan, isShown: { true })
        XCTAssertNotNil(shown)
        XCTAssertEqual(notices.withLock { $0 }, [])

        let gone = try await send(request).pay(plan, isShown: { false })
        XCTAssertNil(gone)
        XCTAssertEqual(notices.withLock { $0 }, [.paid])
        XCTAssertEqual(host.paid.map(\.recipient), ["request", "request"])
    }

    // MARK: Hardware wallet

    func testASignedPaymentIsSignedAgainOnlyWhenItProvablyNeverWentOut() async throws {
        let transaction = PaykitSignedTransaction.paying([(address, 1500)])
        let signed = HwFundingSignedTx(serializedTx: transaction.bytes, miningFeeSats: 200, feeRate: 2, totalSpent: 1700)
        try sends.save("a1", PaykitRailOnchainSend(route: .signed, address: address, sats: 1500, startedAt: 1))
        let attempt = attempt(.onchain, signed: transaction)

        func pay(_ result: PaykitPayResult, isShown: Bool = true) async -> (result: Result<HwFundingBroadcastResult, Error>, open: SendRoute?) {
            host.answer = .success(PaykitPayment(result: result, attempt: attempt))
            var open: SendRoute?
            do {
                return try await (.success(HwSendSignView.pay(
                    signed, with: send(request), walletId: transaction.walletId, sats: 1500, satsPerVbyte: 2,
                    destination: request.destination(.onchain), tags: ["Rent"], isShown: { isShown }, onOpen: { open = $0 }
                )), open)
            } catch {
                return (.failure(error), open)
            }
        }

        let paid = await pay(.outcome(.paid(attemptId: "a1", proofMessageId: nil)))
        XCTAssertEqual(try paid.result.get().txId, transaction.txid)
        XCTAssertNil(paid.open)
        XCTAssertEqual(host.paid.first?.plan.signedTransaction, transaction)
        XCTAssertEqual(host.paid.first?.plan.tags, ["Rent"])

        for (result, route) in [
            (.outcome(.pending(attemptId: "a1")), .hardwarePending(attemptId: "a1", walletId: transaction.walletId, transactionId: transaction.txid)),
            (.unknown, .unclearPending), (.mayBePaid, .unclearPending),
        ] as [(PaykitPayResult, SendRoute)] {
            let open = await pay(result)
            XCTAssertEqual(open.open, route)
            XCTAssertThrowsError(try open.result.get()) { XCTAssertEqual($0 as? HwTransferError, .broadcastUncertain, "\(result)") }
        }

        for result in [.refused(code: "blocked"), .outcome(.failed(attemptId: "a1", reason: "refused"))] as [PaykitPayResult] {
            let refused = await pay(result)
            XCTAssertNil(refused.open)
            XCTAssertThrowsError(try refused.result.get()) { XCTAssertTrue($0 is PreparedOnchainSendNotSubmitted, "\(result)") }
        }

        let gone = await pay(.outcome(.pending(attemptId: "a1")), isShown: false)
        XCTAssertNil(gone.open)
        XCTAssertThrowsError(try gone.result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testAnEarlierSignedPaymentIsOnlyBroadcastAgainNeverPaidAsASecondOne() throws {
        let transaction = PaykitSignedTransaction.paying([(address, 1500)])
        let signed = HwFundingSignedTx(serializedTx: transaction.bytes, miningFeeSats: 200, feeRate: 2, totalSpent: 1700)
        XCTAssertFalse(HwSendSignView.isHeldByPaykit(nil, sends: sends))
        XCTAssertFalse(HwSendSignView.isHeldByPaykit(signed, sends: sends))

        try sends.save("a1", PaykitRailOnchainSend(
            route: .signed, address: address, sats: 1500, startedAt: 1, candidateTxid: transaction.txid
        ))
        XCTAssertTrue(HwSendSignView.isHeldByPaykit(signed, sends: sends))

        sends.update("a1") { $0.notSent = true }
        XCTAssertFalse(HwSendSignView.isHeldByPaykit(signed, sends: sends), "It provably never went out")
    }

    func testTheScreenOfASignedPaymentLeavesOnlyOnceThePaymentEnded() {
        let payment = SendPendingScreen.HardwarePayment(attemptId: "a1", walletId: "trezor:1", transactionId: txid)
        var attempt = attempt(.onchain)
        XCTAssertNil(SendPendingScreen.hardwareRoute(for: nil, payment: payment, context: request))
        XCTAssertNil(SendPendingScreen.hardwareRoute(for: attempt, payment: payment, context: request))

        attempt.state = .paid
        XCTAssertEqual(
            SendPendingScreen.hardwareRoute(for: attempt, payment: payment, context: request),
            .recoveredSuccess(paymentId: txid, walletId: "trezor:1")
        )
        attempt.state = .failed
        guard case let .failure(failure) = SendPendingScreen.hardwareRoute(for: attempt, payment: payment, context: request) else {
            return XCTFail("A payment that never went out can be tried again")
        }
        XCTAssertEqual(failure.incomingPaymentRequestId, request.incomingPaymentRequest?.id)
    }

    // MARK: Paying a contact without a request

    func testAContactWhoseListWaitsOnTheClockIsNeverAskedForItsPublicDetails() async throws {
        host.refusal = .RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list_clock_behind"))

        let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)

        XCTAssertEqual(payment, .failure(messageKey: "wallet__contact_pay_clock_behind"))
        XCTAssertEqual(host.askedPublic, [false])
    }

    func testAContactWithoutPrivateDetailsIsAskedForItsPublicOnes() async throws {
        for code in ["waiting_for_list", "no_destination"] {
            host.refusal = .RetryLater(failure: PaykitFakeFailure(code: code))
            host.askedPublic = []

            let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)

            XCTAssertEqual(payment, .failure(messageKey: "slashtags__error_pay_empty_msg"), code)
            XCTAssertEqual(host.askedPublic, [false, true], code)
        }
    }

    // MARK: Retry

    func testAPaykitPaymentOffersItsRetryOnlyOnceItWasRefusedOrDropped() {
        let send = savingsSend(status: .unknown)
        XCTAssertTrue(send.canRetrySamePayment)
        XCTAssertFalse(SendPendingScreen.offersRetry(send, isSparkExitFunding: false, releaseOffered: true))
        XCTAssertTrue(SendPendingScreen.offersRetry(send, isSparkExitFunding: false, releaseOffered: true, isPaykitRetryOffered: true))
        XCTAssertFalse(
            SendPendingScreen.offersRetry(nil, isSparkExitFunding: false, releaseOffered: false, isPaykitRetryOffered: true),
            "The screen of a payment Paykit can't tell about follows none"
        )
    }

    // MARK: Swaps

    func testASwapIsPaidByItsReviewedProviderForAtMostTheFeeShown() throws {
        let swap = swapRoute(sats: 20000, swapFeeSats: 100)
        XCTAssertEqual(swap.reviewedFeeSats, 351, "100 for the swap, 201 and 50 to route its hold invoice")

        let plan = try send(contact).plan(swap: swap, sats: 20000)

        XCTAssertEqual(plan.rail, .onchain)
        XCTAssertEqual(plan.amountSats, 20000)
        XCTAssertTrue(plan.viaSpending)
        XCTAssertEqual(plan.spendingFeeCapSats, 351)
        XCTAssertEqual(plan.swapProvider, "provider")
    }

    func testOnlyAPaymentThatSentNothingAsReviewedIsReviewedAgain() {
        func isOutdated(_ reason: String?, viaSpending: Bool = true, state: PaykitMethodAttempt.State = .failed) -> Bool {
            var attempt = attempt(.onchain)
            attempt.viaSpending = viaSpending
            attempt.state = state
            attempt.failureReason = reason
            return send(contact).isSpendingOutdated(PaykitPayment(result: .outcome(.failed(attemptId: "a1", reason: "")), attempt: attempt))
        }

        XCTAssertTrue(isOutdated(PaykitPaymentRefusal.routeChanged.rawValue))
        XCTAssertTrue(isOutdated(PaykitLivePaymentRails.feeAboveReviewed))
        XCTAssertFalse(isOutdated(PaykitLivePaymentRails.feeAboveReviewed, viaSpending: false), "Savings approves its fee on its own")
        XCTAssertFalse(isOutdated(PaykitPaymentRefusal.withdrawalSettling.rawValue), "No other way pays it meanwhile")
        XCTAssertFalse(isOutdated(nil, state: .submitting), "It may still go out")
    }

    // MARK: Warnings

    /// 3.2.1's warnings: over half of the balance, over $100 when that is on, and a fee over $10 or over half of the amount.
    func testALargeAmountOrAHighFeeIsWarnedAboutForARequestAndAContact() throws {
        let currency = try dollars()

        for context in [request, contact] {
            let app = AppViewModel()
            app.contactPaymentContext = context
            app.scannedOnchainInvoice = OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil)
            app.scannedLightningInvoice = LightningInvoice(
                bolt11: "lnbcrt1", paymentHash: Data(), amountSatoshis: 0, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
                description: nil, networkType: .regtest, payeeNodeId: nil
            )
            let wallet = WalletViewModel()
            wallet.totalOnchainSats = 10_000_000
            wallet.totalLightningSats = 10_000_000

            func warnings(_ source: WalletType, sats: UInt64, fee: Int = 0, warnsOver100: Bool = true) -> [SendConfirmationView.WarningType] {
                app.selectedWalletToPayFrom = source
                wallet.sendAmountSats = sats
                return SendConfirmationView.amountWarnings(
                    app: app, wallet: wallet, currency: currency, hardwareBalanceSats: nil, transactionFee: fee, warnsOver100: warnsOver100
                )
            }

            for source in [WalletType.onchain, .lightning] {
                XCTAssertEqual(warnings(source, sats: 100_000), [], "$100")
                XCTAssertEqual(warnings(source, sats: 100_001), [.amount])
                XCTAssertEqual(warnings(source, sats: 100_001, warnsOver100: false), [], "The user turned the $100 warning off")
                XCTAssertEqual(warnings(source, sats: 5_000_000, warnsOver100: false), [], "Half of the balance")
                XCTAssertEqual(warnings(source, sats: 5_000_001, warnsOver100: false), [.balance])
            }
            XCTAssertEqual(warnings(.onchain, sats: 1000, fee: 500), [], "Half of the amount")
            XCTAssertEqual(warnings(.onchain, sats: 1000, fee: 501), [.feePercentage])
            XCTAssertEqual(warnings(.onchain, sats: 90000, fee: 10000), [], "$10")
            XCTAssertEqual(warnings(.onchain, sats: 90000, fee: 10001), [.fee])
            XCTAssertEqual(warnings(.lightning, sats: 1000, fee: 501), [], "The mining fee isn't paid from Spending")

            // Spark pays the same address from Spending, at its own fee.
            app.paykitRoute = PaykitRouteUi(
                endpoints: [], offersSparkLeg: true,
                serviceLeg: ServiceRouteLeg(
                    service: SparkManager.routeService, endpoint: PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: address),
                    delivered: .sats(1000), debit: .sats(1501), atomicity: "trusted", validUntilUnix: 0
                )
            )
            XCTAssertEqual(warnings(.lightning, sats: 1000), [.feePercentage])
        }
    }

    /// A swap warns as a mining fee does, about the most it can cost: its own fee, 1% of the hold and 50 sats.
    func testASwapsHighFeeIsWarnedAbout() throws {
        let currency = try dollars()
        let app = AppViewModel()
        app.contactPaymentContext = contact
        app.scannedOnchainInvoice = OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil)
        app.selectedWalletToPayFrom = .lightning
        let wallet = WalletViewModel()
        wallet.totalLightningSats = 10_000_000

        func warnings(sats: UInt64, swapFeeSats: UInt64) -> [SendConfirmationView.WarningType] {
            app.paykitSwapRoute = swapRoute(sats: sats, swapFeeSats: swapFeeSats)
            wallet.sendAmountSats = sats
            return SendConfirmationView.amountWarnings(
                app: app, wallet: wallet, currency: currency, hardwareBalanceSats: nil, transactionFee: 0, warnsOver100: true
            )
        }

        XCTAssertEqual(warnings(sats: 1000, swapFeeSats: 436), [], "Half of the amount")
        XCTAssertEqual(warnings(sats: 1000, swapFeeSats: 437), [.feePercentage])
        XCTAssertEqual(warnings(sats: 90000, swapFeeSats: 8961), [], "$10")
        XCTAssertEqual(warnings(sats: 90000, swapFeeSats: 8962), [.fee])
    }

    func testAnLnurlOver100DollarsIsWarnedAboutForARequestAndAContact() throws {
        let currency = try dollars()

        for context in [request, contact] {
            let app = AppViewModel()
            app.contactPaymentContext = context
            app.lnurlPayData = LnurlPayData(
                uri: "lnurl1", callback: "https://example.com", minSendable: 100_001_000, maxSendable: 1_000_000_000, metadataStr: "[]",
                commentAllowed: nil, allowsNostr: false, nostrPubkey: nil
            )
            let wallet = WalletViewModel()
            wallet.sendAmountSats = nil
            XCTAssertTrue(LnurlPayConfirm.isOver100Usd(app: app, wallet: wallet, currency: currency), "A fixed one is paid without an amount")
            wallet.sendAmountSats = 100_000
            XCTAssertFalse(LnurlPayConfirm.isOver100Usd(app: app, wallet: wallet, currency: currency))
            wallet.sendAmountSats = 100_001
            XCTAssertTrue(LnurlPayConfirm.isOver100Usd(app: app, wallet: wallet, currency: currency))
        }
    }

    // MARK: Helpers

    private func send(_ context: ContactPaymentContext) -> PaykitSend {
        PaykitSend(
            context: context, host: host, sends: sends, attempts: OnchainSendAttemptService(store: journal),
            effects: PaykitAppOutcomeEffects(
                checks: PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite!).json")),
                linkContact: { _, _ in }, notify: { [notices] notice in notices.withLock { $0.append(notice) } }, swapHoldHash: { _ in nil }
            )
        )
    }

    private var destinations: [PaykitDestination] {
        [PaykitDestination(
            appId: Data([4]), endpoint: "btc-regtest-p2wpkh", payload: address, payloadHash: Data([5]), amount: PaykitBitcoin.amount(sats: 1500)
        )]
    }

    private var contact: ContactPaymentContext {
        ContactPaymentContext(publicKey: "contact", destinations: destinations)
    }

    private func swapRoute(sats: UInt64, swapFeeSats: UInt64) -> PaykitSwapRoute {
        let endpoint = PaykitEndpoint(methodId: "btc-regtest-p2wpkh", value: address)
        return PaykitSwapRoute(endpoint: endpoint, quote: PubkySwapRouteQuote(
            providerPubky: "provider", quoteId: "quote-1", endpoint: endpoint, deliveredSat: sats, lockSat: sats, debitSat: sats + swapFeeSats,
            serviceFeeSat: swapFeeSats, providerOnchainFeeSat: 0, claimFeeSat: 0, totalFeeSat: swapFeeSats, atomicity: "", validUntilUnix: 0,
            providersQuoted: 1
        ))
    }

    private lazy var request: ContactPaymentContext = {
        let request = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open,
                held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "payee"
        )
        return ContactPaymentContext(publicKey: request.payee, incomingPaymentRequest: request, destinations: destinations)
    }()

    private func attempt(_ rail: PaykitMethodAttempt.Rail, signed: PaykitSignedTransaction? = nil) -> PaykitMethodAttempt {
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: rail == .lightning ? PaykitBitcoin.lightningBolt11 : "btc-regtest-p2wpkh",
            payload: rail == .lightning ? "lnbcrt1" : address, amountValue: "0.000015", rail: rail, createdAtMs: 1
        )
        attempt.signedTransaction = signed
        if rail == .lightning {
            attempt.bolt11 = "lnbcrt1"
            attempt.paymentHash = paymentHash
        }
        return attempt
    }

    private func savingsSend(status: OnchainSendAttempt.Status) -> OnchainSendAttempt {
        var send = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: PaykitLivePaymentRails.requestId("a1"), orderId: nil,
            address: address, amountSats: 1500, isMaxAmount: false, status: status, txid: txid
        )
        send.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainSendInput(txid: String(repeating: "ef", count: 32), vout: 0)], satsPerVbyte: 2, paymentIdentity: nil,
            candidateTxids: [txid]
        )
        return send
    }

    /// Prices at $100,000 for a bitcoin, so 1,000 sats are a dollar.
    private func dollars() throws -> CurrencyViewModel {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let rate = FxRate(
            symbol: "BTCUSD", lastPrice: "100000", base: "BTC", baseName: "Bitcoin", quote: "USD", quoteName: "US Dollar", currencySymbol: "$",
            currencyFlag: "", lastUpdatedAt: 0
        )
        try UserDefaults.standard.set(JSONEncoder().encode([rate]), forKey: "cached_fx_rates")
        return CurrencyViewModel(currencyService: OfflineCurrencyService())
    }
}

/// Answers every payment the same and keeps what it was asked to pay.
private final class AnsweringHost: PaykitRequestsHost, @unchecked Sendable {
    var answer: Result<PaykitPayment, Error> = .failure(PaykitRequestsError.walletUnavailable)
    private(set) var paid: [(recipient: String, plan: PaykitPaymentPlan)] = []
    var refusal: WalletError?
    var askedPublic: [Bool] = []

    func destinations(ofContact _: String, amount _: Amount, isPublic: Bool) async throws -> [PaykitDestination] {
        askedPublic.append(isPublic)
        if let refusal {
            throw refusal
        }
        return []
    }

    func pay(_: RequestId, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        paid.append(("request", plan))
        return try answer.get()
    }

    func payContact(_ publicKey: String, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        paid.append((publicKey, plan))
        return try answer.get()
    }

    func incomingRequests() async throws -> [PaykitIncomingRequest] {
        []
    }

    func decline(_: RequestId) async throws {}

    func sendRequest(to _: String, sats _: UInt64, note _: String, expiresAt _: Date?,
                     endpoints _: [ListEndpoint]) async throws -> PaykitSentRequest
    {
        throw PaykitRequestsError.walletUnavailable
    }

    func sentRequests() async throws -> [PaykitSentRequest] {
        []
    }

    func cancelSentRequest(_: UUID) async throws {}
}
