@testable import Bitkit
import BitkitCore
import LDKNode
import os
import Paykit
import SwiftUI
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

    /// Another payment can be on the screen by the time it is known where this one goes.
    func testNoScreenOpensForAPaymentThatSendLeftMeanwhile() async throws {
        try sends.save("a1", PaykitRailOnchainSend(route: .savings, address: address, sats: 1500, startedAt: 1, candidateTxid: txid))
        try journal.save([savingsSend(status: .unknown)])
        let context = contact
        var refused = attempt(.onchain)
        refused.state = .failed
        refused.failureReason = PaykitPaymentRefusal.earlierSendOpen.rawValue
        let cases: [(outcome: PaymentOutcome, end: PaymentOutcome, attempt: PaykitMethodAttempt, told: PaykitAppOutcomeEffects.Notice)] = [
            (.pending(attemptId: "a1"), .paid(attemptId: "a1", proofMessageId: nil), attempt(.onchain), .contactPaid),
            (.failed(attemptId: "a1", reason: "refused"), .pending(attemptId: "a1"), refused, .contactPaymentFailed),
        ]

        for (outcome, end, attempt, told) in cases {
            for isLeft in [false, true] {
                notices.withLock { $0 = [] }
                let app = AppViewModel()
                app.contactPaymentContext = context
                journal.whileLoading = {
                    guard isLeft else { return }
                    DispatchQueue.main.sync { MainActor.assumeIsolated { app.resetSendState() } }
                }
                let send = send(context)

                let route = await send.nextScreen(
                    after: PaykitPayment(result: .outcome(outcome), attempt: attempt), retryRoute: .confirm, routingCacheResetAttempted: false,
                    in: app
                )
                try await send.effects.apply(end, payment: nil, attempt: attempt, isShown: false)

                XCTAssertEqual(route == nil, isLeft, "\(outcome), left: \(isLeft)")
                XCTAssertEqual(notices.withLock { $0 }, isLeft ? [told] : [], "\(outcome), left: \(isLeft)")
            }
        }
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
                let messageKey = destination == nil ? "wallet__payment_request_refused" : "wallet__payment_request_mismatch"
                XCTAssertEqual(($0 as? PaykitSendRefused)?.message, t(messageKey))
            }
        }
    }

    func testAContactIsPaidOnlyWhatWasPreviewed() async throws {
        let destination = try XCTUnwrap(contact.destination(.onchain))
        host.answer = .success(PaykitPayment(result: .unknown, attempt: nil))

        let plan = try send(contact).plan(rail: .onchain, sats: 1500, destination: destination)
        _ = try await send(contact).pay(plan, isShown: { true })

        XCTAssertEqual(plan.destination, destination)
        XCTAssertEqual(host.paid.map(\.recipient), ["contact"])
        XCTAssertEqual(host.paid.map(\.plan), [plan])
        XCTAssertThrowsError(try send(contact).plan(rail: .onchain, sats: 4000, destination: destination)) {
            XCTAssertEqual($0 as? PaykitDestinationChanged, PaykitDestinationChanged(), "Another amount is previewed first")
        }
        XCTAssertThrowsError(try send(contact).plan(rail: .onchain, sats: 1500, destination: nil)) {
            XCTAssertTrue($0 is PaykitSendRefused)
        }
    }

    /// Also for a request that ended meanwhile, whose review then closes and says so.
    func testAPaymentWhoseDestinationChangedAsksForANewReviewAndShowsNoFailure() async throws {
        let cases: [(context: ContactPaymentContext, code: String, asksForReview: Bool)] = [
            (request, "destination_changed", true), (contact, "destination_changed", true),
            (request, "public_endpoint_changed", true), (contact, "public_endpoint_changed", true),
            (request, "conflict", true), (contact, "conflict", true),
            (request, "cancelled", true), (request, "rejected", true), (request, "not_found", true),
            (contact, "no_destination", true), (request, "no_destination", false), (contact, "no_private_lists", true),
            (request, "no_private_lists", false), (contact, "identity_unconfirmed", false), (request, "unsupported_endpoint", false),
        ]
        for (context, code, asksForReview) in cases {
            notices.withLock { $0 = [] }
            host.answer = .success(PaykitPayment(result: .refused(code: code), attempt: nil))
            let send = send(context)
            let plan = try send.plan(rail: .onchain, sats: 1500, destination: context.destination(.onchain))
            do {
                let payment = try await send.pay(plan, isShown: { true })
                XCTAssertFalse(asksForReview, code)
                XCTAssertTrue(payment.flatMap(send.failure) is PaykitSendRefused, code)
            } catch is PaykitDestinationChanged {
                XCTAssertTrue(asksForReview, code)
            }
            XCTAssertEqual(notices.withLock { $0 }, [], "Its screen is there to show it: \(code)")
            do {
                let gone = try await send.pay(plan, isShown: { false })
                XCTAssertNil(gone, code)
                XCTAssertFalse(asksForReview, code)
            } catch is CancellationError {
                XCTAssertTrue(asksForReview, "Without its screen there is no review to show again: \(code)")
            }
            XCTAssertEqual(notices.withLock { $0 }, context.incomingPaymentRequest == nil ? [.contactPaymentFailed] : [], code)
        }
        XCTAssertEqual(host.paid.count, cases.count * 2, "Nothing is paid again by itself")
    }

    func testAHardwarePaymentWhoseDestinationChangedIsNotKeptForItsOldAddress() async {
        let transaction = PaykitSignedTransaction.paying([(address, 1500)])
        let signed = HwFundingSignedTx(serializedTx: transaction.bytes, miningFeeSats: 200, feeRate: 2, totalSpent: 1700)
        let cases = [(contact, "destination_changed"), (request, "cancelled"), (request, "rejected"), (request, "not_found")]
        for (context, code) in cases {
            host.answer = .success(PaykitPayment(result: .refused(code: code), attempt: nil))
            for isShown in [true, false] {
                do {
                    _ = try await HwSendSignView.pay(
                        signed, wasHandedOver: false, with: send(context), walletId: "hw", sats: 1500, satsPerVbyte: 2,
                        destination: context.destination(.onchain), tags: [], isShown: { isShown },
                        onOpen: { XCTFail("\(code) opened \($0)") }
                    )
                    XCTFail("Nothing was paid: \(code)")
                } catch {
                    let underlying = (error as? PreparedOnchainSendNotSubmitted)?.underlying
                    XCTAssertTrue(isShown ? underlying is PaykitDestinationChanged : underlying is CancellationError, "\(code): \(error)")
                }
            }
        }
    }

    func testAnLnurlIsPaidWithTheCommentAndTheTagsTheUserGaveIt() throws {
        let lnurl = PaykitDestination(
            appId: Data([4]), endpoint: PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz", payloadHash: Data([5]),
            amount: PaykitBitcoin.amount(sats: 4000)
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

    /// Another payment can be on the screen by then, so what says that a contact's payment sent nothing names no reason.
    func testTheAppSaysOnceThatAContactsPaymentSentNothingOnceItsScreenIsGone() async throws {
        var unsent = attempt(.onchain)
        unsent.state = .failed
        unsent.failureReason = PaykitPaymentRefusal.earlierSendOpen.rawValue
        let answers: [Result<PaykitPayment, Error>] = [
            .success(PaykitPayment(result: .refused(code: "identity_unconfirmed"), attempt: nil)),
            .success(PaykitPayment(result: .outcome(.failed(attemptId: "a1", reason: "refused")), attempt: unsent)),
            .failure(WalletError.Storage(failure: .Unknown)),
            .failure(PaykitSendRefused(reason: "earlier payment to this contact unanswered", message: t("usdt__error_pending"))),
        ]
        for answer in answers {
            notices.withLock { $0 = [] }
            host.answer = answer
            let send = send(contact)
            let plan = try send.plan(rail: .onchain, sats: 1500, destination: contact.destination(.onchain))

            do {
                let gone = try await send.pay(plan, isShown: { false })
                XCTAssertNil(gone, "\(answer)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(answer): \(error)")
            }

            XCTAssertEqual(notices.withLock { $0 }, [.contactPaymentFailed], "\(answer)")
        }
    }

    func testAPaymentSaysNothingOnceItsIdentityLeft() async throws {
        host.whilePaying = { @MainActor in ToastWindowManager.shared.removePaymentToasts() }
        let answers: [Result<PaykitPayment, Error>] = [
            .success(PaykitPayment(result: .refused(code: "identity_unconfirmed"), attempt: nil)),
            .success(PaykitPayment(result: .refused(code: "destination_changed"), attempt: nil)),
            .success(PaykitPayment(result: .outcome(.paid(attemptId: "a1", proofMessageId: nil)), attempt: nil)),
            .success(PaykitPayment(result: .outcome(.uncertain(attemptId: "a1")), attempt: nil)),
            .failure(PaykitSendRefused(reason: "amount differs", message: t("wallet__contact_pay_refused"))),
        ]
        for answer in answers {
            for context in [request, contact] {
                host.answer = answer
                let send = send(context)
                let plan = try send.plan(rail: .onchain, sats: 1500, destination: context.destination(.onchain))

                do {
                    let gone = try await send.pay(plan, isShown: { false })
                    XCTAssertNil(gone, "\(answer)")
                } catch {
                    XCTAssertTrue(error is CancellationError, "\(answer): \(error)")
                }

                XCTAssertEqual(notices.withLock { $0 }, [], "\(answer)")
            }
        }
    }

    func testAPaymentThatTheWalletLeftSaysNothingOnceItsScreenIsGone() async throws {
        for error in [CancellationError(), WalletError.Closed] as [Error] {
            host.answer = .failure(error)
            let send = send(contact)
            let plan = try send.plan(rail: .onchain, sats: 1500, destination: contact.destination(.onchain))

            do {
                _ = try await send.pay(plan, isShown: { false })
                XCTFail("Nothing was paid: \(error)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertEqual(notices.withLock { $0 }, [])
    }

    /// USDT's review shows itself how its payment goes on, also after a link took Send over.
    func testAUsdtPaymentThatSentNothingIsNeverTakenForASentOne() async throws {
        let send = send(ContactPaymentContext(publicKey: "contact", destinations: [usdt]))

        let unsent: [PaykitPayResult] = [.refused(code: "blocked"), .outcome(.failed(attemptId: "a1", reason: "no balance"))]
        for result in unsent {
            host.answer = .success(PaykitPayment(result: result, attempt: nil))
            for isShown in [true, false] {
                do {
                    _ = try await send.pay(
                        usdt: usdtQuote,
                        for: UsdtSendSession(),
                        isShown: { isShown },
                        onOpen: { XCTFail("\(result) opened \($0)") }
                    )
                    XCTFail("\(result) counts as sent, shown: \(isShown)")
                } catch {
                    XCTAssertEqual(error is CancellationError, !isShown, "\(result) says why only where Send still has the payment")
                }
            }
        }

        let sent: [PaykitPayResult] = [
            .outcome(.paid(attemptId: "a1", proofMessageId: nil)), .outcome(.pending(attemptId: "a1")), .unknown,
        ]
        for result in sent {
            host.answer = .success(PaykitPayment(result: result, attempt: nil))
            for isShown in [true, false] {
                let payment = try await send.pay(
                    usdt: usdtQuote,
                    for: UsdtSendSession(),
                    isShown: { isShown },
                    onOpen: { XCTFail("\(result) opened \($0)") }
                )
                XCTAssertEqual(payment.result, result, "It is never offered for another swipe, shown: \(isShown)")
            }
        }
    }

    /// As when it expired, or another wallet of this identity paid it. The review would call it submitted, or offer it for another
    /// swipe.
    func testAUsdtPaymentOfARequestThatIsOverLeavesItsReview() async throws {
        let send = send(usdtRequest)

        for (result, messageKey) in expired + paidBefore {
            host.answer = .success(PaykitPayment(result: result, attempt: nil))
            for isShown in [true, false] {
                var opened: [SendRoute] = []
                do {
                    _ = try await send.pay(usdt: usdtQuote, for: UsdtSendSession(), isShown: { isShown }, onOpen: { opened.append($0) })
                    XCTFail("\(result) counts as sent, shown: \(isShown)")
                } catch {
                    XCTAssertTrue(error is CancellationError, "\(result), shown: \(isShown): \(error)")
                }
                XCTAssertEqual(opened.count, isShown ? 1 : 0, "\(result)")
                if let route = opened.first {
                    checkEnd(route, of: result, messageKey: messageKey)
                }
            }
        }
    }

    func testAnOpeningOfSendPaysUsdtOnceUnlessNothingWasSent() async throws {
        let contact = usdtContact
        typealias Case = (context: ContactPaymentContext, answer: Result<PaykitPayment, Error>, paysAgain: Bool)
        func answered(_ result: PaykitPayResult) -> Result<PaykitPayment, Error> {
            .success(PaykitPayment(result: result, attempt: nil))
        }
        var cases: [Case] = [
            (contact, answered(.outcome(.paid(attemptId: "a1", proofMessageId: nil))), false),
            (contact, answered(.outcome(.pending(attemptId: "a1"))), false),
            (contact, answered(.unknown), false),
            (contact, answered(.refused(code: "blocked")), true),
            (contact, answered(.outcome(.failed(attemptId: "a1", reason: "no balance"))), true),
            (contact, answered(.refused(code: "destination_changed")), true),
            (usdtRequest, answered(.refused(code: "cancelled")), true),
            (contact, .failure(PaykitRequestsError.walletUnavailable), true),
        ]
        cases += expired.map { (usdtRequest, answered($0.result), true) }
        cases += paidBefore.map { (usdtRequest, answered($0.result), false) }
        for (context, answer, paysAgain) in cases {
            for isShown in [true, false] {
                let session = UsdtSendSession()
                host.answer = answer
                let paid = host.paid.count
                _ = try? await send(context).pay(usdt: usdtQuote, for: session, isShown: { isShown }, onOpen: { _ in })
                do {
                    _ = try await send(context).pay(usdt: usdtQuote, for: session, isShown: { isShown }, onOpen: { _ in })
                } catch UsdtError.PendingTransfer {
                    XCTAssertFalse(paysAgain, "\(answer)")
                } catch {
                    XCTAssertTrue(paysAgain, "\(answer): \(error)")
                }
                XCTAssertEqual(host.paid.count - paid, paysAgain ? 2 : 1, "\(answer), shown: \(isShown)")
            }
        }
    }

    /// The next review would show the payment to the details before.
    func testAUsdtPaymentWhoseDetailsChangedIsNotKeptForTheNextReview() async throws {
        for (context, code, isKept) in [
            (usdtContact, "destination_changed", false), (usdtContact, "blocked", true), (usdtRequest, "cancelled", false),
            (usdtRequest, "rejected", false), (usdtRequest, "not_found", false),
        ] {
            let send = send(context)
            let session = UsdtSendSession()
            session.payment = UsdtSendPayment()
            host.answer = .success(PaykitPayment(result: .refused(code: code), attempt: nil))
            do {
                _ = try await send.pay(
                    usdt: usdtQuote, for: session, isShown: { true }, onOpen: { XCTFail("\(code) opened \($0)") }
                )
                XCTFail("Expected \(code) to be refused")
            } catch {
                XCTAssertEqual(error is PaykitDestinationChanged, !isKept)
            }
            XCTAssertEqual(session.payment != nil, isKept, code)
        }
    }

    /// Paykit can also throw why it refused, which the review would show as any other error and offer for another try.
    func testAUsdtPaymentOfARequestThatIsOverLeavesItsReviewAlsoWhenPaykitThrows() async {
        let doubt = PaykitFakeRefusal(.mayBePaid(doubt: nil))
        let ends: [(failure: PaykitFakeFailure, result: PaykitPayResult, messageKey: String?, paysAgain: Bool)] = [
            (PaykitFakeFailure(code: "deadline_passed"), .refused(code: "deadline_passed"), "wallet__payment_request_expired", true),
            (
                PaykitFakeFailure(code: "already_paid"), .refused(code: "already_paid"), "subscriptions__allowance_request_already_paid",
                false
            ),
            (PaykitFakeFailure(code: "may_be_paid", refusal: doubt), .mayBePaid, nil, false),
        ]
        for (failure, result, messageKey, paysAgain) in ends {
            for error in refusals(failure) {
                for isShown in [true, false] {
                    let session = UsdtSendSession()
                    let paid = host.paid.count
                    var opened: [SendRoute] = []
                    let end = await usdtEnd(of: error, for: session, isShown: isShown) { opened.append($0) }

                    XCTAssertTrue(end is CancellationError, "\(result), shown: \(isShown): \(String(describing: end))")
                    XCTAssertEqual(opened.count, isShown ? 1 : 0, "\(result)")
                    if let route = opened.first {
                        checkEnd(route, of: result, messageKey: messageKey)
                    }
                    let next = await usdtEnd(of: error, for: session, isShown: isShown) { _ in }
                    XCTAssertEqual(isPending(next), !paysAgain, "\(result), shown: \(isShown)")
                    XCTAssertEqual(host.paid.count - paid, paysAgain ? 2 : 1, "\(result), shown: \(isShown)")
                }
            }
        }
    }

    func testAUsdtRefusalThatPaykitThrowsSaysWhyInTheReview() async {
        let cases = [
            (usdtRequest, "waiting_for_list", "wallet__payment_request_waiting_for_details"),
            (usdtRequest, "blocked", "wallet__payment_request_unavailable"),
            (usdtContact, "identity_unavailable", "wallet__payment_request_identity_unconfirmed"),
            (usdtContact, "blocked", "wallet__contact_pay_refused"),
        ]
        for (context, code, messageKey) in cases {
            for error in refusals(PaykitFakeFailure(code: code)) {
                let end = await usdtEnd(of: error, context: context)
                XCTAssertEqual(end as? PaykitSendRefused, PaykitSendRefused(reason: code, message: t(messageKey)), code)
            }
        }
        let paused = await usdtEnd(of: WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")))
        XCTAssertEqual((paused as? PaykitSendRefused)?.message, t("subscriptions__phone_paused_description"))
    }

    func testAUsdtPaymentIsReviewedAgainAlsoWhenPaykitThrowsThatItsDetailsChanged() async {
        let withdrawn = PaykitFakeRefusal(.attemptFailed, underlying: PaykitFakeRefusal(.destination))
        for failure in [
            PaykitFakeFailure(code: "destination_changed"), PaykitFakeFailure(code: "attempt_failed", refusal: withdrawn),
            PaykitFakeFailure(code: "cancelled"),
        ] {
            for error in refusals(failure) {
                let session = UsdtSendSession()
                session.payment = UsdtSendPayment()

                let end = await usdtEnd(of: error, for: session)

                XCTAssertTrue(end is PaykitDestinationChanged, "\(failure.code()): \(String(describing: end))")
                XCTAssertNil(session.payment)
            }
        }
    }

    /// Those without a code, those whose code has no words, and those that can't tell what went out, whatever their code is.
    func testAnyOtherErrorOfAUsdtPaymentStaysInItsReview() async {
        let unclear = PaykitFakeFailure(code: "cancelled")
        let errors: [WalletError] = refusals(PaykitFakeFailure(code: "transport")) + [
            .OutcomeUnknown(failure: unclear), .OutcomeUnknown(failure: PaykitFakeFailure(code: "cancelled", keptBatch: Data([1]))),
            .Storage(failure: .Unknown), .Storage(failure: .Unavailable), .Recovery(failure: PaykitFakeFailure(code: "alarm")),
            .InvalidInput(field: "amount"), .NotJoined, .EnrollmentUnavailable, .EnrollmentConflict, .SignerRestoreRequired, .NotSigner,
            .UpdateRequired, .ApprovalRefused, .RandomUnavailable, .Reentrant, .PaymentMethodWithoutLookup, .RuntimeUnavailable,
        ]
        for (index, error) in errors.enumerated() {
            let end = await usdtEnd(of: error)
            XCTAssertTrue(end is WalletError, "\(index): \(String(describing: end))")
        }
        let closed = await usdtEnd(of: WalletError.Closed)
        XCTAssertTrue(closed is CancellationError, "The wallet went away, which is nothing to report")
    }

    /// The review shows it as submitted.
    func testAThrownRefusalDoesNotEndAUsdtPaymentThatTheWalletLists() async {
        for error in refusals(PaykitFakeFailure(code: "cancelled")) {
            let listed = await usdtEnd(of: error, listed: ["quote"])
            XCTAssertTrue(listed is WalletError, String(describing: listed))
            let other = await usdtEnd(of: error, listed: ["another"])
            XCTAssertTrue(other is PaykitDestinationChanged, String(describing: other))
        }
    }

    func testAThrownRefusalOfABitcoinPaymentIsThrownOn() async throws {
        let send = send(request)
        let plan = try send.plan(rail: .onchain, sats: 1500, destination: request.destination(.onchain))
        for error in refusals(PaykitFakeFailure(code: "cancelled")) {
            host.answer = .failure(error)
            do {
                _ = try await send.pay(plan, isShown: { true })
                XCTFail("Expected the refusal")
            } catch {
                XCTAssertTrue(error is WalletError, "\(error)")
            }
        }
    }

    /// No screen of Send says it.
    func testAPaymentThatMayBePaidAlreadyIsToldAlsoWhileSendIsOpen() async throws {
        let divergent = PaymentOutcome.recordDivergent(attemptId: "a1", record: Data([1]))
        let cases: [(outcome: PaymentOutcome, isShown: Bool)] = [
            (.uncertain(attemptId: "a1"), true), (.uncertain(attemptId: "a1"), false), (divergent, true), (divergent, false),
        ]
        var send = send(request)
        send.effects.isPaidInApp = { $0 == "a2" }
        let plan = try send.plan(rail: .onchain, sats: 1500, destination: request.destination(.onchain))

        for (outcome, isShown) in cases {
            notices.withLock { $0 = [] }
            host.answer = .success(PaykitPayment(result: .outcome(outcome), attempt: nil))
            let payment = try await send.pay(plan, isShown: { isShown })

            XCTAssertEqual(payment != nil, isShown)
            XCTAssertEqual(notices.withLock { $0 }, [.needsCheck], "\(outcome), open: \(isShown)")
        }
    }

    func testAPaymentTheAppSawSettleIsntDoubted() async throws {
        for isShown in [true, false] {
            notices.withLock { $0 = [] }
            host.answer = .success(PaykitPayment(result: .outcome(.uncertain(attemptId: "a1")), attempt: attempt(.lightning)))
            var send = send(request)
            send.effects.isPaidInApp = { $0 == "a1" }

            _ = try await send.pay(send.plan(rail: .onchain, sats: 1500, destination: request.destination(.onchain)), isShown: { isShown })

            XCTAssertEqual(notices.withLock { $0 }, [], "open: \(isShown)")
        }
    }

    /// Paykit can't write how a payment ended while its service is away, though the payment's method says that it paid.
    func testAPaymentWhoseMethodPaidIsShownAsSentBeforePaykitHasWrittenIt() async throws {
        for isShown in [true, false] {
            notices.withLock { $0 = [] }
            var attempt = attempt(.lightning)
            attempt.paysFor = "request"
            let unwritten = PaykitPayment(result: .outcome(.paidOutcomeUnwritten(attemptId: "a1")), attempt: attempt)
            host.answer = .success(unwritten)
            let send = send(request)

            _ = try await send.pay(send.plan(rail: .onchain, sats: 1500, destination: request.destination(.onchain)), isShown: { isShown })

            XCTAssertEqual(notices.withLock { $0 }, isShown ? [] : [.paid], "open: \(isShown)")
            let route = await send.route(after: unwritten)
            guard case .success = route else { return XCTFail("\(route)") }
        }
    }

    func testAPaymentThatEndsOnItsPendingScreenIsToldOnlyWithoutThatScreen() async throws {
        let onchain = SendRoute.onchainOperationPending(OnchainSendPendingContext(attemptId: UUID(), walletId: "wallet0", txid: txid))
        let spark = SendRoute.sparkWithdrawalPending(SparkWithdrawalAttempt(address: address, amountSats: 1500))
        let cases: [(name: String, routes: [SendRoute], shown: Bool?, isOpen: Bool, told: [PaykitAppOutcomeEffects.Notice])] = [
            ("open", [onchain, spark], nil, true, []),
            ("closed before the end", [onchain, spark], nil, false, [.paid]),
            ("closed after it showed the end", [onchain, spark], true, false, []),
            ("closed after it showed a failure", [onchain, spark], false, false, [.paid]),
            ("open without knowing the payment", [.unclearPending], nil, true, [.paid]),
        ]

        for (name, routes, shown, isOpen, told) in cases {
            for route in routes {
                notices.withLock { $0 = [] }
                let app = AppViewModel()
                app.contactPaymentContext = request
                let send = send(request)
                await send.follow(PaykitPayment(result: .outcome(.pending(attemptId: "a1")), attempt: nil), to: route, in: app)
                if let shown {
                    app.showedPaymentEnd(isPaid: shown)
                }
                if !isOpen {
                    app.resetSendState()
                }

                try await send.effects.apply(.paid(attemptId: "a1", proofMessageId: nil), payment: nil, attempt: nil, isShown: false)

                XCTAssertEqual(notices.withLock { $0 }, told, "\(name): \(route)")
            }
        }
    }

    func testAPaymentShownAsPaidIsNotToldAsFailedLater() async throws {
        let onchain = SendRoute.onchainOperationPending(OnchainSendPendingContext(attemptId: UUID(), walletId: "wallet0", txid: txid))
        for isOpen in [true, false] {
            notices.withLock { $0 = [] }
            let app = AppViewModel()
            app.contactPaymentContext = request
            let send = send(request)
            await send.follow(PaykitPayment(result: .outcome(.pending(attemptId: "a1")), attempt: nil), to: onchain, in: app)
            app.showedPaymentEnd(isPaid: true)
            if !isOpen {
                app.resetSendState()
            }

            try await send.effects.apply(.failed(attemptId: "a1", reason: "refused"), payment: nil, attempt: nil, isShown: false)

            XCTAssertEqual(notices.withLock { $0 }, [], "open: \(isOpen)")
        }
    }

    /// The end was left to the screen of Send, which closed only after the identity that paid had left.
    func testAnEndItsPendingScreenDidNotShowIsNotToldAfterASignOut() async throws {
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        let onchain = SendRoute.onchainOperationPending(OnchainSendPendingContext(attemptId: UUID(), walletId: "wallet0", txid: txid))
        let paid = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)

        for outcome in [paid, .failed(attemptId: "a1", reason: "refused")] {
            ToastWindowManager.shared.hideToast()
            let context = ContactPaymentContext(publicKey: "contact", destinations: [])
            let app = AppViewModel()
            app.contactPaymentContext = context
            let send = send(context)
            await send.follow(PaykitPayment(result: .outcome(.pending(attemptId: "a1")), attempt: nil), to: onchain, in: app)
            try await send.effects.apply(outcome, payment: nil, attempt: nil, isShown: false)
            ToastWindowManager.shared.removePaymentToasts()

            app.resetSendState()

            XCTAssertNil(ToastWindowManager.shared.currentToast, "\(outcome)")
            XCTAssertEqual(app.isPaid(attempt: "a1"), outcome == paid, "\(outcome)")
        }
    }

    /// Paykit can tell the end before the pending screen finds out, and the user close Send in between.
    func testAnEndItsPendingScreenDidNotShowIsToldOnceSendCloses() async throws {
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        let onchain = SendRoute.onchainOperationPending(OnchainSendPendingContext(attemptId: UUID(), walletId: "wallet0", txid: txid))
        let paid = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        let failed = PaymentOutcome.failed(attemptId: "a1", reason: "refused")
        let cases: [(outcome: PaymentOutcome, shown: Bool?, toast: String?)] = [
            (paid, nil, "PaymentRequestPaidToast"), (failed, nil, "PaymentRequestFailedToast"),
            (paid, true, nil), (failed, false, nil), (paid, false, "PaymentRequestPaidToast"), (failed, true, nil),
        ]

        for (outcome, shown, toast) in cases {
            let name = "\(outcome), shown as paid: \(String(describing: shown))"
            ToastWindowManager.shared.hideToast()
            notices.withLock { $0 = [] }
            let app = AppViewModel()
            app.contactPaymentContext = request
            let send = send(request)
            await send.follow(PaykitPayment(result: .outcome(.pending(attemptId: "a1")), attempt: nil), to: onchain, in: app)
            try await send.effects.apply(outcome, payment: nil, attempt: nil, isShown: false)
            if let shown {
                app.showedPaymentEnd(isPaid: shown)
            }
            XCTAssertNil(ToastWindowManager.shared.currentToast, name)

            app.resetSendState()
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.accessibilityIdentifier, toast, name)
            XCTAssertEqual(notices.withLock { $0 }, [], name)

            ToastWindowManager.shared.hideToast()
            app.resetSendState()
            XCTAssertNil(ToastWindowManager.shared.currentToast, "\(name): told once")
        }
    }

    /// The toast names no one, but it is about a payment of the identity that left.
    func testAPendingPaymentThatEndsAfterASignOutSaysNothing() async {
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        // With Send still on the payment, its screen is told first and the toast comes once Send closes.
        for (isOnScreen, leaves) in [(false, false), (false, true), (true, false), (true, true)] {
            let name = "on screen: \(isOnScreen), signed out: \(leaves)"
            let context = ContactPaymentContext(publicKey: "contact", destinations: [])
            let app = AppViewModel()
            app.contactPaymentContext = isOnScreen ? context : nil
            await app.followPendingPayment("abcd", attemptId: "a1", context: context) { nil }
            ToastWindowManager.shared.hideToast()

            if isOnScreen {
                app.failPendingPayment("abcd")
            }
            if leaves {
                ToastWindowManager.shared.removePaymentToasts()
            }
            if isOnScreen {
                app.resetSendState()
            } else {
                app.failPendingPayment("abcd")
            }

            XCTAssertEqual(ToastWindowManager.shared.currentToast == nil, leaves, name)
            ToastWindowManager.shared.hideToast()
        }
    }

    // MARK: Hardware wallet

    func testASignedPaymentIsSignedAgainOnlyWhenItProvablyNeverWentOut() async throws {
        let transaction = PaykitSignedTransaction.paying([(address, 1500)])
        let signed = HwFundingSignedTx(serializedTx: transaction.bytes, miningFeeSats: 200, feeRate: 2, totalSpent: 1700)
        try sends.save("a1", PaykitRailOnchainSend(route: .signed, address: address, sats: 1500, startedAt: 1))
        let attempt = attempt(.onchain, signed: transaction)

        func pay(
            _ result: PaykitPayResult, wasHandedOver: Bool = false, isShown: Bool = true
        ) async -> (result: Result<HwFundingBroadcastResult, Error>, open: SendRoute?) {
            host.answer = .success(PaykitPayment(result: result, attempt: attempt))
            var open: SendRoute?
            do {
                return try await (.success(HwSendSignView.pay(
                    signed, wasHandedOver: wasHandedOver, with: send(request), walletId: transaction.walletId, sats: 1500, satsPerVbyte: 2,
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
        _ = await pay(.outcome(.paid(attemptId: "a1", proofMessageId: nil)), wasHandedOver: true)
        XCTAssertEqual(host.paid.last?.plan.signedTransaction?.wasHandedOver, true, "A server refusing it proves nothing any more")

        let hidden = await pay(.outcome(.paid(attemptId: "a1", proofMessageId: nil)), isShown: false)
        XCTAssertEqual(try hidden.result.get().txId, transaction.txid, "A link took Send over meanwhile")

        let pending = SendRoute.hardwarePending(attemptId: "a1", walletId: transaction.walletId, transactionId: transaction.txid)
        for isShown in [true, false] {
            for (result, route) in [
                (.outcome(.pending(attemptId: "a1")), pending), (.unknown, .unclearPending),
            ] as [(PaykitPayResult, SendRoute)] {
                let open = await pay(result, isShown: isShown)
                XCTAssertEqual(open.open, route, "\(result) shown: \(isShown)")
                XCTAssertThrowsError(try open.result.get()) {
                    XCTAssertEqual($0 as? HwTransferError, .broadcastUncertain, "\(result) shown: \(isShown)")
                }
            }

            for result in [
                .refused(code: "blocked"), .refused(code: "destination_changed"), .outcome(.failed(attemptId: "a1", reason: "refused")),
            ] as [PaykitPayResult] {
                let refused = await pay(result, isShown: isShown)
                XCTAssertNil(refused.open)
                XCTAssertThrowsError(try refused.result.get()) {
                    guard let notSubmitted = $0 as? PreparedOnchainSendNotSubmitted else {
                        return XCTFail("\(result) shown: \(isShown): \($0)")
                    }
                    XCTAssertEqual(notSubmitted.underlying is CancellationError, !isShown, "Without its screen the app told it: \(result)")
                }
            }

            for (result, messageKey) in expired + paidBefore {
                let refused = await pay(result, isShown: isShown)
                try checkEnd(XCTUnwrap(refused.open, "\(result) shown: \(isShown)"), of: result, messageKey: messageKey)
                XCTAssertThrowsError(try refused.result.get()) {
                    XCTAssertTrue($0 is PreparedOnchainSendNotSubmitted, "It never went out: \(result) shown: \(isShown): \($0)")
                }
            }
        }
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

    func testAnEarlierSignedPaymentIsNotBroadcastAgainWhileAnotherPhoneHasTheWallet() throws {
        defer { PaykitWalletPause.shared.set(false) }
        let transaction = PaykitSignedTransaction.paying([(address, 1500)])
        let signed = HwFundingSignedTx(serializedTx: transaction.bytes, miningFeeSats: 200, feeRate: 2, totalSpent: 1700)
        PaykitWalletPause.shared.set(true)
        XCTAssertNoThrow(try HwSendSignView.checkBroadcastAgain(nil, sends: sends))
        XCTAssertNoThrow(try HwSendSignView.checkBroadcastAgain(signed, sends: sends), "No payment of Paykit's")

        try sends.save("a1", PaykitRailOnchainSend(
            route: .signed, address: address, sats: 1500, startedAt: 1, candidateTxid: transaction.txid
        ))
        XCTAssertThrowsError(try HwSendSignView.checkBroadcastAgain(signed, sends: sends)) {
            XCTAssertTrue(PaykitWalletPause.isRefusal($0), "The user reads that another phone goes on with the wallet: \($0)")
        }

        PaykitWalletPause.shared.set(false)
        XCTAssertNoThrow(try HwSendSignView.checkBroadcastAgain(signed, sends: sends))
    }

    func testTheScreenOfASignedPaymentLeavesOnlyOnceThePaymentEnded() {
        let payment = SendPendingScreen.HardwarePayment(attemptId: "a1", walletId: "trezor:1", transactionId: txid)
        var attempt = attempt(.onchain)
        XCTAssertNil(SendPendingScreen.hardwareRoute(for: nil, payment: payment, context: request))
        XCTAssertNil(SendPendingScreen.hardwareRoute(for: attempt, payment: payment, context: request))

        attempt.state = .paid
        for paysFor in [nil, "period"] {
            attempt.paysFor = paysFor
            XCTAssertEqual(
                SendPendingScreen.hardwareRoute(for: attempt, payment: payment, context: request),
                .recoveredSuccess(paymentId: txid, walletId: "trezor:1", paysFor: paysFor)
            )
        }
        attempt.state = .failed
        guard case let .failure(failure) = SendPendingScreen.hardwareRoute(for: attempt, payment: payment, context: request) else {
            return XCTFail("A payment that never went out can be tried again")
        }
        XCTAssertEqual(failure.incomingPaymentRequestId, request.incomingPaymentRequest?.id)
    }

    /// A link that can't be read empties Send, while the screens of the hardware wallet stay on their payment.
    func testTheEndOfASignedPaymentIsToldOnceAlsoWhenALinkEmptiedSend() async throws {
        try isolatePaykitStorage()
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        let cases: [(name: String, linkCameWhileSigning: Bool, isShownFirst: Bool)] = [
            ("a link while signing, shown first", true, true), ("a link while signing, told first", true, false),
            ("a link while pending, shown first", false, true), ("a link while pending, told first", false, false),
        ]
        for (name, linkCameWhileSigning, isShownFirst) in cases {
            ToastWindowManager.shared.hideToast()
            notices.withLock { $0 = [] }
            let app = AppViewModel()
            if !linkCameWhileSigning {
                app.contactPaymentContext = request
            }
            let effects = send(request).effects
            func tell() async throws {
                try await effects.apply(.paid(attemptId: "a1", proofMessageId: nil), payment: nil, attempt: nil, isShown: false)
            }

            try await whilePending(app) { path in
                app.resetSendState()
                if !isShownFirst {
                    try await tell()
                }
                try keepAttempt(.paid)
                await eventually("Sent opens after \(name)") { !path().isEmpty }
                XCTAssertEqual(path(), [.recoveredSuccess(paymentId: txid, walletId: "trezor:1")], name)
                if isShownFirst {
                    try await tell()
                }
            }

            XCTAssertEqual(notices.withLock { $0 }, [], name)
            XCTAssertNil(ToastWindowManager.shared.currentToast, name)
        }
    }

    func testTheEndOfASignedPaymentIsToldOnceItsScreenIsGoneWithoutHavingShownIt() async throws {
        try isolatePaykitStorage()
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        ToastWindowManager.shared.hideToast()
        let effects = send(request).effects

        try await whilePending(AppViewModel()) { _ in
            try await effects.apply(.paid(attemptId: "a1", proofMessageId: nil), payment: nil, attempt: nil, isShown: false)
            XCTAssertEqual(notices.withLock { $0 }, [], "Its screen is there to show it")
            XCTAssertNil(ToastWindowManager.shared.currentToast)
        }

        await eventually("the end is told") { ToastWindowManager.shared.currentToast?.accessibilityIdentifier == "PaymentRequestPaidToast" }
    }

    func testASignedPaymentThatFailedIsTriedAgainAsItsRequestAlsoWhenALinkEmptiedSend() async throws {
        try isolatePaykitStorage()

        try await whilePending(AppViewModel()) { path in
            try keepAttempt(.failed)
            await eventually("the failure opens") { !path().isEmpty }
            guard case let .failure(failure) = path().last else { return XCTFail("\(path())") }
            XCTAssertEqual(failure.incomingPaymentRequestId, request.incomingPaymentRequest?.id)
        }
    }

    func testAnEarlierPaymentThatBlockedTheFirstOneIsNotTheFirstPayment() throws {
        let id = RequestId(payee: Data(repeating: 1, count: 32), requestHash: Data(repeating: 2, count: 32))
        let startMs = Date().paykitMs
        let subscription = try XCTUnwrap(PaykitSubscription(RecurringRequest(
            id: id, record: Data([3]), amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", proposalExpiresAtMs: nil,
            acceptanceCreatedAtMs: nil, status: .open,
            recurrence: Recurrence(every: 1, unit: .month, anchor: startMs, startsAt: startMs, endsAt: nil), periods: []
        ), payee: "payee"))
        let approved = PaykitIncomingRequest.ID(request: id, periodStart: startMs)
        let firstPayment = SubscriptionFirstPayment(subscription, request: approved)

        XCTAssertTrue(firstPayment.isPaid(by: approved.journalKey))
        XCTAssertFalse(firstPayment.isPaid(by: nil), "An ordinary Savings payment")
        XCTAssertFalse(firstPayment.isPaid(by: PaykitIncomingRequest.ID(request: id, periodStart: startMs - 1).journalKey), "Another period")
    }

    func testOnlyARetryMadeOnThePendingScreenOrAPaymentOfARequestEndsOnTheSentScreen() async throws {
        try isolatePaykitStorage()
        try keepSparkRecords()
        var paykitAttempt = attempt(.onchain)
        paykitAttempt.paysFor = "period"
        try PaykitMethodJournalFile.live.save([paykitAttempt])
        let sentTxid = String(repeating: "cd", count: 32)
        let sent = OnchainSendResult.accepted(txid: sentTxid)
        let refused = OnchainSendResult.rejected(txid: sentTxid, reason: "min relay fee not met")
        let cases: [(name: String, retry: OnchainSendResult?, isSparkFunding: Bool, paysFor: String?, opensSent: Bool)] = [
            ("retried here", sent, false, nil, true),
            ("found again without a retry", nil, false, nil, false),
            ("found again after the node refused a retry", refused, false, nil, false),
            ("a Spark funding retried here", sent, true, nil, false),
            ("a subscription's period, found again without a retry", nil, false, "period", true),
        ]
        for (name, retry, isSparkFunding, paysFor, opensSent) in cases {
            let walletId = OnchainSendAttemptService.walletId(index: LightningService.shared.currentWalletIndex)
            let store = MemoryAttemptStore()
            let service = OnchainSendAttemptService(store: store, localFollowup: SentFollowup())
            let node = PreparedAttemptNodeMock()
            node.currentWalletIndex = LightningService.shared.currentWalletIndex
            _ = try await service.send(
                using: node, address: "bcrt1qoriginal", amountSats: node.amount, satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false,
                requestId: paysFor.map { _ in PaykitLivePaymentRails.requestId("a1") }
            )
            let original = try XCTUnwrap(store.snapshot().first)
            let context = OnchainSendPendingContext(attemptId: original.id, walletId: walletId, txid: original.txid)

            let retrySubmission = OSAllocatedUnfairLock(initialState: false)
            if let retry {
                (node.txid, node.result) = (sentTxid, retry)
                try await SendPendingScreen.noting(retrySubmission, check: {}) { beforeSubmission in
                    try await service.retrySamePayment(
                        using: node, context: context, satsPerVbyte: 2, beforeSubmission: beforeSubmission, authorize: { _, _ in }
                    )
                }
            }
            var found = try XCTUnwrap(store.snapshot().first)
            if found.status != .accepted {
                (found.status, found.txid) = (.accepted, original.txid)
            }
            found.sparkFunding = isSparkFunding ? true : nil
            try store.save([found])
            let paidTxid = try XCTUnwrap(found.txid)

            var path: [SendRoute] = []
            let screen = SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, routingCacheResetAttempted: false,
                attemptService: OnchainSendAttemptService(store: store, localFollowup: SentFollowup()),
                ordinaryPendingContext: context,
                retrySubmission: retrySubmission,
                navigationPath: Binding(get: { path }, set: { path = $0 })
            )
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(ActivityListViewModel())
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(SheetViewModel())
            .environmentObject(WalletViewModel())
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = UIHostingController(rootView: screen)
            window.isHidden = false
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            await eventually("\(name): the payment is found accepted") { store.snapshot().first?.localFollowupComplete == true }
            try await Task.sleep(for: .seconds(1))

            XCTAssertEqual(
                path, opensSent ? [.recoveredSuccess(paymentId: paidTxid, walletId: WalletScope.default, paysFor: paysFor)] : [], name
            )
        }
    }

    func testAUsdtPaymentThatMayBePaidShowsNoBitcoinAmountOfAnEarlierChoice() async {
        let (app, wallet) = (AppViewModel(), WalletViewModel())
        // A source picked before USDT left it.
        wallet.sendAmountSats = 4321

        for usesUsdt in [false, true] {
            app.paykitUsesUsdt = usesUsdt
            let screen = SendPendingScreen(
                paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, routingCacheResetAttempted: false, isUnclear: true,
                navigationPath: .constant([])
            )
            let text = await shownText(of: screen, with: t("wallet__send_pending"), app: app, wallet: wallet)
            XCTAssertEqual(text.contains("321"), !usesUsdt, text)
        }
    }

    func testAFailedUsdtPaymentIsNotNamedAfterTheBitcoinWalletChosenBefore() async {
        let app = AppViewModel()
        app.selectedWalletToPayFrom = .lightning
        let context = SendFailureContext(error: PaykitSendRefused(reason: "blocked", message: "No"), retryRoute: .confirm)

        for usesUsdt in [false, true] {
            app.paykitUsesUsdt = usesUsdt
            let text = await shownText(
                of: SendFailure(context: context) { _ in }, with: t("common__try_again"), app: app, wallet: WalletViewModel()
            )
            XCTAssertEqual(text.contains(t("wallet__send_error_tx_failed").lowercased()), usesUsdt, text)
            XCTAssertEqual(SendFailure.paymentMethod(in: app), usesUsdt ? "usdt" : "lightning")
        }
    }

    func testASendThatOpensAfterTheEarlierPaymentWentThroughClosesUnlessItCantLeave() async throws {
        defer { try? PaykitMethodJournalFile.live.save([]) }
        // No news of its end comes any more.
        try keepAttempt(.paid)
        for canLeave in [true, false] {
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            var context = ContactPaymentContext(publicKey: "payee", destinations: [])
            context.payAgain = PaykitPayAgainConsent(
                again: PaykitPayAgain(payer: Data([1]), payee: Data([2]), attemptIds: ["a1"], isAgreed: true), isBeforeLock: app.lockCheck()
            )
            XCTAssertTrue(app.claimContactPaymentContext(context))
            sheets.showSheet(.send, data: SendConfig(view: .confirm))
            var isAsked = false
            let send = Color.clear
                .modifier(PayAgainAlert(canLeave: {
                    isAsked = true
                    return canLeave
                }))
                .environmentObject(ActivityListViewModel())
                .environmentObject(app)
                .environmentObject(NavigationViewModel())
                .environmentObject(sheets)
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = UIHostingController(rootView: send)
            window.isHidden = false
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }

            await eventually("Send looks whether it can leave") { isAsked }

            XCTAssertEqual(sheets.activeSheetConfiguration == nil, canLeave)
        }
    }

    /// What `screen` shows once `known` is there.
    private func shownText(of screen: some View, with known: String, app: AppViewModel, wallet: WalletViewModel) async -> String {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: screen
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(ActivityListViewModel())
            .environmentObject(app)
            .environmentObject(NavigationViewModel())
            .environmentObject(SheetViewModel())
            .environmentObject(wallet))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        var text = ""
        await eventually("\(known) is shown", pollEvery: .milliseconds(100)) {
            text = (try? renderedText(window)) ?? ""
            return text.contains(known.lowercased())
        }
        return text
    }

    /// Runs `body` while Send shows the pending screen of the signed payment `a1`. `path` is where Send went from there.
    private func whilePending(_ app: AppViewModel, _ body: (_ path: () -> [SendRoute]) async throws -> Void) async throws {
        try keepAttempt(.submitting)
        app.followPayment(attemptId: "a1", context: request)
        var path: [SendRoute] = []
        let screen = SendPendingScreen(
            paymentHash: nil, retryRoute: .confirm, paymentRequest: nil, routingCacheResetAttempted: false,
            hardware: .init(attemptId: "a1", walletId: "trezor:1", transactionId: txid),
            navigationPath: Binding(get: { path }, set: { path = $0 })
        )
        .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
        .environmentObject(SettingsViewModel.shared)
        .environmentObject(ActivityListViewModel())
        .environmentObject(app)
        .environmentObject(NavigationViewModel())
        .environmentObject(SheetViewModel())
        .environmentObject(WalletViewModel())
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: screen)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        await eventually("the pending screen is there") { app.attemptOnScreen == "a1" }
        try await body { path }
    }

    private func keepAttempt(_ state: PaykitMethodAttempt.State) throws {
        var attempt = attempt(.onchain)
        attempt.state = state
        try PaykitMethodJournalFile.live.save([attempt])
    }

    // MARK: What a refusal says

    func testARefusalSaysTheSameWhenPayingAndWhenOpeningARequestAndNamesNoRequestToAContact() {
        let refused = "wallet__contact_pay_refused"
        let cases: [(codes: [String], request: String, contact: String)] = [
            (
                [
                    "waiting_for_list", "records_unlisted", "records_not_listed", "read_again", "call_again", "client_not_now",
                    "scope_keys_awaited", "value_awaits_key", "no_service_time",
                ],
                "wallet__payment_request_waiting_for_details", "wallet__payment_request_waiting_for_details"
            ),
            // This phone's to set right, so it isn't told that details are awaited.
            (["waiting_for_list_clock_behind"], "wallet__contact_pay_clock_behind", "wallet__contact_pay_clock_behind"),
            (
                ["identity_unconfirmed", "identity_unavailable", "dispatch_unavailable", "wait_ended", "transport_no_answer"],
                "wallet__payment_request_identity_unconfirmed", "wallet__payment_request_identity_unconfirmed"
            ),
            (
                ["may_be_paid", "may_be_paid_reconcile", "payment_in_progress", "being_handled_by_other_wallet"],
                "wallet__payment_request_needs_check", "wallet__payment_request_needs_check"
            ),
            (["deadline_passed", "payment_time_outside"], "wallet__payment_request_expired", refused),
            (
                ["transfer", "destination", "cancelled", "rejected", "not_found", "blocked", "counterparty_blocked"],
                "wallet__payment_request_unavailable", refused
            ),
            // The request stays open.
            (["no_destination", "unsupported_endpoint", "transport", "anything_else"], "wallet__payment_request_refused", refused),
        ]
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }

        for (codes, requestKey, contactKey) in cases {
            for code in codes {
                let refusal = PaykitPayment(result: .refused(code: code), attempt: nil)
                XCTAssertEqual((send(request).failure(refusal) as? PaykitSendRefused)?.message, t(requestKey), code)
                XCTAssertEqual((send(contact).failure(refusal) as? PaykitSendRefused)?.message, t(contactKey), code)

                ToastWindowManager.shared.hideToast()
                PaymentRequestObstacle(refusal: code).toast(in: AppViewModel())
                XCTAssertEqual(ToastWindowManager.shared.currentToast?.description, t(requestKey), code)
            }
        }
    }

    func testARequestIsNotCalledGoneWhenOpeningItFailed() {
        let cases: [(error: Error, obstacle: PaymentRequestObstacle?)] = [
            (PaykitRequestsError.walletUnavailable, .refused),
            (WalletError.Closed, .refused),
            (URLError(.notConnectedToInternet), .refused),
            (WalletError.RetryLater(failure: PaykitFakeFailure(code: "identity_unavailable")), .contactUnchecked),
            (WalletError.Permanent(failure: PaykitFakeFailure(code: "already_paid")), .alreadyPaid),
            (WalletError.Permanent(failure: PaykitFakeFailure(code: "cancelled")), .unavailable),
            (WalletError.Permanent(failure: PaykitFakeFailure(code: "rejected")), .unavailable),
            (PaykitSendRefused(reason: "blocked", message: ""), .unavailable),
            (WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")), .walletPaused),
            (CancellationError(), nil),
        ]
        for (error, obstacle) in cases {
            XCTAssertEqual(PaymentRequestObstacle(opening: error), obstacle, "\(error)")
        }
    }

    // MARK: Paying a contact without a request

    /// Whatever the contact can be paid with: Paykit would take the next payment for one more.
    func testAContactWhosePaymentHasNoAnswerIsNotOpenedForAnotherOne() async throws {
        host.contactAnswer = { [destinations] _, _ in destinations }
        host.contactsBeingPaid = ["contact"]

        let whilePaying = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)
        XCTAssertEqual(whilePaying, .failure(messageKey: "usdt__error_pending"))
        XCTAssertEqual(host.contactAsks, [])

        let other = try await PaykitContactPayment.resolve("other", includesUsdt: false, host: host)
        host.contactsBeingPaid = []
        let answered = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)
        XCTAssertEqual([other, answered], [.open(destinations), .open(destinations)])
    }

    /// Who never sent a list may not have added this wallet back, so it isn't waited for.
    func testASavedContactWithoutAUsableListIsNeverAskedForItsPublicDetails() async throws {
        host.contacts = ["contact"]
        for (code, messageKey) in [
            ("waiting_for_list", "contacts__pay_private_link_pending"), ("no_destination", "slashtags__error_pay_empty_msg"),
        ] {
            host.contactAnswer = { _, _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: code)) }
            host.contactAsks = []

            let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)

            XCTAssertEqual(payment, .failure(messageKey: messageKey), code)
            XCTAssertEqual(host.contactAsks.map(\.isPublic), [false], code)
        }
        XCTAssertFalse(host.hasWaited)
    }

    func testASavedContactWhoseListIsUsedUpOrExpiredIsWaitedForAsOn32() async throws {
        host.contacts = ["contact"]
        host.listSenders = ["contact"]
        host.contactAnswer = { _, _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")) }

        let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)

        XCTAssertEqual(payment, .failure(messageKey: "contacts__pay_private_link_pending"))
        XCTAssertEqual(host.contactAsks.map(\.isPublic), [false])
        XCTAssertEqual(host.waits, [.seconds(12)])
        XCTAssertTrue(host.hasWaited)
    }

    func testASavedContactOpensOnceItsNextListArrives() async throws {
        let shown = destinations[0]
        let hasArrived = OSAllocatedUnfairLock(initialState: false)
        let (arrivals, continuation) = AsyncStream<Void>.makeStream()
        host.contacts = ["contact"]
        host.listSenders = ["contact"]
        host.arrivals = arrivals
        host.contactAnswer = { _, _ in
            guard hasArrived.withLock({ $0 }) else { throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")) }
            return [shown]
        }
        let host = host
        let opening = Task { try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host) }
        try await waitUntil { host.contactAsks.count == 1 }

        // One that this wallet can't use yet either, then one it can.
        continuation.yield()
        try await waitUntil { host.contactAsks.count == 2 }
        hasArrived.withLock { $0 = true }
        continuation.yield()

        let payment = try await opening.value
        XCTAssertEqual(payment, .open([shown]))
        XCTAssertEqual(host.contactAsks.map(\.isPublic), [false, false, false])
    }

    /// Paykit says that it waits for a list also when it couldn't ask for one, and none can arrive then.
    func testAContactIsSaidToBeConnectingOnlyWhileTheFeedCanBeRead() async throws {
        host.contacts = ["contact"]
        host.listSenders = ["contact"]
        host.isReadable = false
        host.contactAnswer = { _, _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")) }

        let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)

        XCTAssertEqual(payment, .failure(messageKey: "wallet__payment_request_identity_unconfirmed"))
        XCTAssertFalse(host.hasWaited)
    }

    func testLeavingEndsTheWaitForASavedContactsList() async throws {
        let (arrivals, continuation) = AsyncStream<Void>.makeStream()
        host.contacts = ["contact"]
        host.listSenders = ["contact"]
        host.arrivals = arrivals
        host.contactAnswer = { _, _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")) }
        let host = host
        let opening = Task { try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host) }
        try await waitUntil { host.contactAsks.count == 1 }

        opening.cancel()

        let end = await opening.result
        XCTAssertThrowsError(try end.get()) { XCTAssertTrue($0 is CancellationError, "Nothing is said, as the user left") }
        continuation.yield()
        XCTAssertEqual(host.contactAsks.count, 1)
    }

    func testASavedContactWhoseAppsSendNoListsIsPaidAtItsPublicDetails() async throws {
        let shown = destinations[0]
        host.contacts = ["contact"]
        host.contactAnswer = { _, isPublic in
            guard isPublic else { throw WalletError.Permanent(failure: PaykitFakeFailure(code: "no_private_lists")) }
            return [shown]
        }

        let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)

        XCTAssertEqual(payment, .open([shown]))
        XCTAssertEqual(host.contactAsks.map(\.isPublic), [false, true])
    }

    func testAReadThatFailedSaysWhyAndNeverLeadsToPublicDetails() async throws {
        let failure = { (code: String) in PaykitFakeFailure(code: code) }
        let others: [(error: WalletError, messageKey: String)] = [
            (.RetryLater(failure: failure("waiting_for_list_clock_behind")), "wallet__contact_pay_clock_behind"),
            (.RetryLater(failure: failure("transport")), "other__try_again"),
            (.RetryLater(failure: failure("homeserver")), "other__try_again"),
            (.RetryLater(failure: failure("client_not_now")), "wallet__payment_request_waiting_for_details"),
            (.RetryLater(failure: failure("read_again")), "wallet__payment_request_waiting_for_details"),
            (.NeedsUser(failure: failure("identity_unconfirmed")), "wallet__payment_request_identity_unconfirmed"),
            (.RetryLater(failure: failure("identity_unavailable")), "wallet__payment_request_identity_unconfirmed"),
            (.RetryLater(failure: failure("dispatch_unavailable")), "wallet__payment_request_identity_unconfirmed"),
            (.RetryLater(failure: failure("wait_ended")), "wallet__payment_request_identity_unconfirmed"),
            (.OutcomeUnknown(failure: failure("transport_no_answer")), "wallet__payment_request_identity_unconfirmed"),
            (.NotSent(failure: failure("unsupported_endpoint")), "slashtags__error_pay_not_opened_msg"),
            (.Permanent(failure: failure("anything_else")), "wallet__contact_pay_refused"),
        ]
        for (error, messageKey) in others {
            host.contactAnswer = { _, _ in throw error }
            host.contactAsks = []

            let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: false, host: host)

            XCTAssertEqual(payment, .failure(messageKey: messageKey), "\(error)")
            XCTAssertEqual(host.contactAsks.map(\.isPublic), [false], "\(error)")
        }
    }

    func testAPubkyIsNotAskedForItsPublicDetailsWhenOneReadFailed() async throws {
        host.contactAnswer = { amount, _ in
            throw WalletError.RetryLater(failure: PaykitFakeFailure(code: amount.asset == PaykitBitcoin.asset ? "transport" : "no_destination"))
        }

        let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: true, host: host)

        XCTAssertEqual(payment, .failure(messageKey: "other__try_again"))
        XCTAssertEqual(host.contactAsks.map(\.isPublic), [false, false])
    }

    /// Paykit isn't asked for the next currency then, as that would take as long again.
    func testAContactWithoutAnAnswerForOneCurrencyIsPaidInTheOther() async throws {
        let shown = destinations[0]
        for answersBitcoin in [true, false] {
            host.contactAsks = []
            host.contactAnswer = { amount, _ in
                guard answersBitcoin, amount.asset == PaykitBitcoin.asset else { throw PaykitSendRefused.noAnswer }
                return [shown]
            }

            let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: true, host: host)

            XCTAssertEqual(payment, answersBitcoin ? .open([shown]) : .failure(messageKey: "wallet__payment_request_identity_unconfirmed"))
            XCTAssertEqual(host.contactAsks.count, answersBitcoin ? 2 : 1)
        }
    }

    func testAPubkyThatIsNotSavedIsPaidAtItsPublicDetails() async throws {
        let shown = destinations[0]
        for code in ["waiting_for_list", "no_destination"] {
            host.contactAnswer = { _, isPublic in
                guard isPublic else { throw WalletError.RetryLater(failure: PaykitFakeFailure(code: code)) }
                return [shown]
            }
            host.contactAsks = []

            let payment = try await PaykitContactPayment.resolve("pubky", includesUsdt: false, host: host)

            XCTAssertEqual(payment, .open([shown]), code)
            XCTAssertEqual(host.contactAsks.map(\.isPublic), [false, true], code)
        }
        let isListed = try await PaykitContactPayment.hasPublicDestinations("pubky", includesUsdt: false, host: host)
        XCTAssertTrue(isListed)

        host.contactAnswer = { _, isPublic in
            throw WalletError.RetryLater(failure: PaykitFakeFailure(code: isPublic ? "no_destination" : "waiting_for_list"))
        }
        let payment = try await PaykitContactPayment.resolve("pubky", includesUsdt: false, host: host)
        XCTAssertEqual(payment, .failure(messageKey: "slashtags__error_pay_empty_msg"))
    }

    func testAContactThatSharedDetailsIsNeverAskedForItsPublicOnes() async throws {
        let shown = destinations[0]
        host.contactAnswer = { _, isPublic in
            XCTAssertFalse(isPublic)
            return [shown]
        }

        let payment = try await PaykitContactPayment.resolve("contact", includesUsdt: true, host: host)

        XCTAssertEqual(payment, .open([shown, shown]))
        XCTAssertEqual(host.contactAsks.map(\.isPublic), [false, false])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 400 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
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

        let asked = PaykitDestination(
            appId: Data([4]), endpoint: "btc-regtest-p2wpkh", payload: address, payloadHash: Data([5]), amount: PaykitBitcoin.amount(sats: 20000)
        )
        let plan = try send(ContactPaymentContext(publicKey: "contact", destinations: [asked])).plan(swap: swap, sats: 20000)

        XCTAssertEqual(plan.rail, .onchain)
        XCTAssertEqual(plan.amountSats, 20000)
        XCTAssertTrue(plan.viaSpending)
        XCTAssertEqual(plan.spendingFeeCapSats, 351)
        XCTAssertEqual(plan.swapProvider, "provider")
        XCTAssertEqual(plan.destination, asked)
        XCTAssertThrowsError(try send(contact).plan(swap: swap, sats: 20000), "The contact was asked for another amount") {
            XCTAssertTrue($0 is PaykitDestinationChanged)
        }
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

    /// A contact can take both, and what was found for bitcoin stays set once the payer picks USDT.
    func testAFailedUsdtPaymentTellsSupportItsOwnDestination() {
        let app = AppViewModel()
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "lnbcrt1", paymentHash: Data(), amountSatoshis: 0, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.contactPaymentContext = ContactPaymentContext(publicKey: "contact", destinations: destinations + [usdt])
        app.selectedWalletToPayFrom = .lightning
        XCTAssertEqual(SendFailure.supportPaymentRequest(in: app), "lnbcrt1")

        app.paykitUsesUsdt = true
        XCTAssertEqual(SendFailure.supportPaymentRequest(in: app), usdt.payload)
        app.contactPaymentContext = nil
        XCTAssertEqual(SendFailure.supportPaymentRequest(in: app), "Unavailable")
    }

    func testAFailedPaymentToTheAddressOfAContactTellsSupportThatAddress() {
        let app = AppViewModel()
        app.scannedOnchainInvoice = OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil)
        app.scannedLightningInvoice = LightningInvoice(
            bolt11: "lnbcrt1", paymentHash: Data(), amountSatoshis: 0, timestampSeconds: 0, expirySeconds: 0, isExpired: false,
            description: nil, networkType: .regtest, payeeNodeId: nil
        )
        app.contactPaymentContext = contact

        app.selectedWalletToPayFrom = .onchain
        XCTAssertEqual(SendFailure.supportPaymentRequest(in: app), address)
        app.selectedWalletToPayFrom = .lightning
        XCTAssertEqual(SendFailure.supportPaymentRequest(in: app), "lnbcrt1")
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

    func testThePayeeIsOnAPaymentThatPaidBeforeSentOpens() async throws {
        for (outcome, payees) in [
            (PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil), ["contact"]), (.uncertain(attemptId: "a1"), []),
            (.failed(attemptId: "a1", reason: "no balance"), []),
        ] {
            let linked = OSAllocatedUnfairLock(initialState: [String]())
            var send = send(contact)
            send.effects = PaykitAppOutcomeEffects(
                checks: send.effects.checks, linkContact: { payee, _ in linked.withLock { $0.append(payee) } }, notify: { _ in true },
                onchainSend: { _ in nil }
            )
            host.answer = .success(PaykitPayment(result: .outcome(outcome), attempt: attempt(.lightning)))

            _ = try await send.pay(send.plan(rail: .lightning, sats: 1500, destination: destinations[0]), isShown: { true })

            XCTAssertEqual(linked.withLock { $0 }, payees)
        }
    }

    // MARK: Helpers

    /// What Paykit answers for a request that expired unpaid, and the text its failure screen has for it.
    private let expired: [(result: PaykitPayResult, messageKey: String?)] = [
        (.refused(code: "deadline_passed"), "wallet__payment_request_expired"),
    ]

    /// The same for one that was paid before or may have been.
    private let paidBefore: [(result: PaykitPayResult, messageKey: String?)] = [
        (.refused(code: "already_paid"), "subscriptions__allowance_request_already_paid"),
        (.refused(code: "being_handled_by_other_wallet"), "wallet__payment_request_needs_check"),
        (.mayBePaid, nil),
    ]

    private func checkEnd(_ route: SendRoute, of result: PaykitPayResult, messageKey: String?) {
        guard let messageKey else { return XCTAssertEqual(route, .unclearPending, "\(result)") }
        guard case let .failure(failure) = route else { return XCTFail("\(result) opened \(route)") }
        XCTAssertEqual(failure.message, t(messageKey), "\(result)")
        XCTAssertEqual(failure.incomingPaymentRequestId, request.incomingPaymentRequest?.id, "Trying again asks first whether it can be paid")
    }

    private let usdt = PaykitDestination(
        appId: Data([4]), endpoint: PaykitUsdt.identifier, payload: "0x1111111111111111111111111111111111111111", payloadHash: Data([6]),
        amount: PaykitUsdt.amount(units: 1_000_000)
    )

    private var usdtContact: ContactPaymentContext {
        ContactPaymentContext(publicKey: "contact", destinations: [usdt])
    }

    private var usdtRequest: ContactPaymentContext {
        ContactPaymentContext(publicKey: request.publicKey, incomingPaymentRequest: request.incomingPaymentRequest, destinations: [usdt])
    }

    /// Every error with which Paykit says that it refused and sent nothing.
    private func refusals(_ failure: WalletFailure) -> [WalletError] {
        [.NotSent(failure: failure), .Permanent(failure: failure), .RetryLater(failure: failure), .NeedsUser(failure: failure)]
    }

    /// What the USDT review gets when Paykit throws `error`, for the request unless `context` is another one.
    private func usdtEnd(
        of error: Error, context: ContactPaymentContext? = nil, for session: UsdtSendSession? = nil, isShown: Bool = true,
        listed: Set<String> = [], onOpen: (SendRoute) -> Void = { XCTFail("Opened \($0)") }
    ) async -> Error? {
        host.answer = .failure(error)
        var send = send(context ?? usdtRequest)
        send.isUsdtListed = { listed.contains($0) }
        do {
            let payment = try await send.pay(usdt: usdtQuote, for: session ?? UsdtSendSession(), isShown: { isShown }, onOpen: onOpen)
            XCTFail("\(payment.result) counts as sent")
            return nil
        } catch {
            return error
        }
    }

    private func isPending(_ error: Error?) -> Bool {
        if case UsdtError.PendingTransfer? = error {
            return true
        }
        return false
    }

    private var usdtQuote: UsdtQuote {
        UsdtQuote(
            bridgeProvider: nil, id: "quote", recipient: usdt.payload, destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000,
            maximumFee: 20, expiresAt: .max
        )
    }

    private func send(_ context: ContactPaymentContext) -> PaykitSend {
        PaykitSend(
            context: context, host: host, sends: sends, attempts: OnchainSendAttemptService(store: journal),
            effects: PaykitAppOutcomeEffects(
                checks: PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite!).json")),
                linkContact: { _, _ in },
                notify: { [notices] notice in
                    notices.withLock { $0.append(notice) }
                    return true
                },
                onchainSend: { _ in nil }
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
final class AnsweringHost: PaykitRequestsHost, @unchecked Sendable {
    var answer: Result<PaykitPayment, Error> = .failure(PaykitRequestsError.walletUnavailable)
    var whilePaying: () async -> Void = {}
    var incoming: [PaykitIncomingRequest] = []
    private(set) var paid: [(recipient: String, plan: PaykitPaymentPlan)] = []
    var contactAnswer: (_ amount: Amount, _ isPublic: Bool) throws -> [PaykitDestination] = { _, _ in [] }
    var contactAsks: [ContactAsk] = []
    var duringContactAsk: () async -> Void = {}
    var contacts: Set<String> = []
    var contactsBeingPaid: Set<String> = []
    /// How the earlier payments to a contact did so far.
    var earlier: [PaykitMethodAttempt.State] = []
    var listSenders: Set<String> = []
    var isReadable = true
    /// What the host yields as the contact's lists arrive; the wait is over at once without it.
    var arrivals: AsyncStream<Void>?
    private(set) var waits: [Duration] = []
    /// Whether someone went on to wait for a list, not only noted since when.
    private(set) var hasWaited = false

    struct ContactAsk: Equatable {
        let amount: Amount
        let isEntered: Bool
        let isPublic: Bool
    }

    func destinations(ofContact _: String, amount: Amount, isEntered: Bool, isPublic: Bool) async throws -> [PaykitDestination] {
        contactAsks.append(ContactAsk(amount: amount, isEntered: isEntered, isPublic: isPublic))
        await duringContactAsk()
        return try contactAnswer(amount, isPublic)
    }

    func isFeedReadable() async throws -> Bool {
        isReadable
    }

    func isContact(_ publicKey: String) async throws -> Bool {
        contacts.contains(publicKey)
    }

    func listArrivals(from _: String, within wait: Duration) -> AsyncStream<Void> {
        waits.append(wait)
        return arrivals ?? AsyncStream(unfolding: { [weak self] in
            self?.hasWaited = true
            return nil
        })
    }

    func hasSentList(_ publicKey: String) -> Bool {
        listSenders.contains(publicKey)
    }

    func contactHold(_ publicKey: String, asked _: PaykitPayAgain?) -> PaykitContactHold? {
        contactsBeingPaid.contains(publicKey) ? .underWay : nil
    }

    func earlierPayments(_: PaykitPayAgain) -> [PaykitMethodAttempt.State] {
        earlier
    }

    func pay(_: RequestId, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        paid.append(("request", plan))
        await whilePaying()
        return try answer.get()
    }

    func payContact(_ publicKey: String, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        paid.append((publicKey, plan))
        await whilePaying()
        return try answer.get()
    }

    func incomingRequests() async throws -> [PaykitIncomingRequest] {
        incoming
    }

    func decline(_: RequestId) async throws {}
    func endSubscription(_: RequestId) async throws -> Bool {
        false
    }

    func sendRequest(
        to _: String, offer _: PaykitRequestOffer, note _: String, expiresAt _: Date?, as _: PaykitRequestSend
    ) async throws -> PaykitSentRequest {
        throw PaykitRequestsError.walletUnavailable
    }

    func sentRequests() async throws -> [PaykitSentRequest] {
        []
    }

    func cancelSentRequest(_: UUID) async throws -> Bool {
        false
    }
}

private struct SentFollowup: OnchainSendLocalFollowupHandling {
    func save(_ attempt: OnchainSendAttempt) async throws -> OnchainActivity {
        let txid = try XCTUnwrap(attempt.txid)
        return OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .sent, txId: txid, value: attempt.amountSats, fee: 100, feeRate: 1,
            address: attempt.address, confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: 1, updatedAt: 1,
            seenAt: nil
        )
    }
}
