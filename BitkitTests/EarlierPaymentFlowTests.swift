@testable import Bitkit
import BitkitCore
import XCTest

/// The question before a payment to a person whom an earlier payment from Savings may still reach.
@MainActor
final class EarlierPaymentFlowTests: XCTestCase {
    private let one = String(repeating: "a1", count: 32)
    private let two = String(repeating: "b2", count: 32)
    private let coin = OnchainOutpoint(txid: String(repeating: "c3", count: 32), vout: 0)
    private let alice = String(repeating: "y", count: 52)
    private let bob = String(repeating: "o", count: 52)

    private let source = OpenPaymentsSource()
    private let backend = ObservingBackend()
    private let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
    private lazy var payments = OnchainOpenPayments(environment: source.environment, defaults: MemoryDefaults())
    private lazy var flow = EarlierPaymentFlow(earlierPayments: earlierPayments)

    /// What happened, in order.
    private var steps: [String] = []
    private var refusesManual: Error?
    private var paidBy: (id: PaykitPaymentRequest.ID, payer: String)?
    private var authorizeError: Error?
    private var isCurrent = true
    private var raisedFee: OnchainRefusal?
    private var canChooseRate = true

    private var earlierPayments: OnchainEarlierPayments {
        OnchainEarlierPayments(
            openPayments: payments, wallet: backend, attempts: attempts,
            requestOfPayment: { [unowned self] _ in paidBy },
            markManualOnly: { [unowned self] _ in
                steps.append("manual")
                if let refusesManual {
                    throw refusesManual
                }
            }
        )
    }

    private var review: EarlierPaymentFlow.Review {
        EarlierPaymentFlow.Review(
            authorize: { [unowned self] payment, isApproved in
                steps.append("authorize \(payment.attempt.address) \(payment.attempt.amountSats) \(isApproved)")
                if let authorizeError {
                    throw authorizeError
                }
                return nil
            },
            toast: { [unowned self] _, text in steps.append(text) },
            contactName: { [alice] in $0.contains(alice) ? "Alice" : nil },
            amountText: { "\($0) sats" },
            isPaid: { _ in true },
            authenticate: { [unowned self] in steps.append("pin") },
            ensureIsCurrent: { [unowned self] in
                guard isCurrent else { throw CancellationError() }
            },
            showPending: { [unowned self] txid, _ in steps.append("pending \(txid)") },
            showActivity: { [unowned self] in steps.append("activity \($0.txId)") },
            close: { [unowned self] in steps.append("close") },
            raiseFee: { [unowned self] in
                raisedFee = $0
                return canChooseRate
            }
        )
    }

    /// Runs the check of a swipe, with an answer for each question, and returns whether the payment goes on.
    private func swipe(
        _ payment: OnchainNewPayment, spending coins: [OnchainOutpoint] = [], request: PaykitPaymentRequest? = nil,
        answers: [EarlierPaymentAlert.Answer]
    ) async throws -> (goesOn: Bool, prompts: [EarlierPaymentAlert.Prompt]) {
        var prompts: [EarlierPaymentAlert.Prompt] = []
        var answers = answers
        let asked = flow.alert.$prompt.compactMap { $0 }.sink { [flow] prompt in
            prompts.append(prompt)
            let answer = answers.isEmpty ? .cancel : answers.removeFirst()
            Task { @MainActor in flow.alert.answer(answer) }
        }
        defer { asked.cancel() }
        do {
            try await flow.check(payment, spending: coins, request: request, review: review)
            XCTAssertTrue(answers.isEmpty, "not asked: \(answers)")
            return (true, prompts)
        } catch is CancellationError {
            XCTAssertTrue(answers.isEmpty, "not asked: \(answers)")
            return (false, prompts)
        }
    }

    private func toAlice(address: String = "bcrt1qnew", isFromSavings: Bool = true) -> OnchainNewPayment {
        OnchainNewPayment(address: address, contact: alice, isFromSavings: isFromSavings)
    }

    // MARK: - When it asks

    func testAPaymentToSomebodyElseIsNotAskedAbout() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        for payment in [OnchainNewPayment(address: "bcrt1qnew", contact: bob), OnchainNewPayment(address: "bcrt1qnew")] {
            let (goesOn, prompts) = try await swipe(payment, answers: [])
            XCTAssertTrue(goesOn)
            XCTAssertEqual(prompts, [])
        }
    }

    func testTheQuestionSaysWhatIsKnownOfTheEarlierPayment() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        var prompts = try await swipe(toAlice(), answers: [.cancel]).prompts
        XCTAssertEqual(prompts, [EarlierPaymentAlert.Prompt(
            text: t("wallet__send_dropped_prompt_text", variables: ["amount": "50000 sats", "recipient": "Alice"]), answers: [.sendAgain, .payAnyway]
        )])

        source.entries = []
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice, state: .unknown)
        await payments.refresh()
        prompts = try await swipe(toAlice(), answers: [.cancel]).prompts
        XCTAssertEqual(prompts, [EarlierPaymentAlert.Prompt(
            text: t("wallet__send_unknown_prompt_text", variables: ["amount": "50000 sats", "recipient": "Alice"]), answers: [.view, .payAnyway]
        )])

        // Without an activity neither the amount nor a way to it is known; the request tells that it is the same person
        source.activities = [:]
        source.requests = [one: [PaykitPaymentRequest.ID(paymentRequestId: "r1", counterparty: alice)]]
        await payments.refresh()
        prompts = try await swipe(toAlice(), answers: [.cancel]).prompts
        XCTAssertEqual(prompts, [EarlierPaymentAlert.Prompt(
            text: t("wallet__send_unknown_prompt_text_no_amount", variables: ["recipient": "Alice"]), answers: [.payAnyway]
        )])
    }

    /// bitkit-core refuses a second payment from Savings to the address of an open one.
    func testPayAnywayIsNotOfferedForTheSameAddressFromSavings() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst")
        for isFromSavings in [true, false] {
            let payment = OnchainNewPayment(address: "BCRT1QFIRST", isFromSavings: isFromSavings)
            let prompts = try await swipe(payment, answers: [.cancel]).prompts
            XCTAssertEqual(prompts.first?.answers, isFromSavings ? [.sendAgain] : [.sendAgain, .payAnyway])
            XCTAssertEqual(prompts.first?.text.contains("bcrt1qfirst"), true, "the recipient when no name is known")
        }
    }

    /// The journal stops a payment from Savings while a send is open; one from elsewhere is asked about.
    func testAnOpenSendIsAskedAboutOnlyForAPaymentFromElsewhere() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil, address: "bcrt1qfirst",
            amountSats: 50000, isMaxAmount: false, status: .unknown, txid: one
        )
        attempt.recoveryContext = OnchainSendRecoveryContext(inputs: [coin], satsPerVbyte: 2, paymentIdentity: nil, candidateTxids: [one])
        source.attempt = attempt
        await payments.refresh()

        let fromSavings = try await swipe(toAlice(), answers: [])
        XCTAssertTrue(fromSavings.goesOn)
        let fromSpending = try await swipe(toAlice(isFromSavings: false), answers: [.view])
        XCTAssertEqual(fromSpending.prompts.first?.answers, [.view, .payAnyway])
        XCTAssertFalse(fromSpending.goesOn)
        XCTAssertEqual(steps, ["pending \(one)"])
    }

    // MARK: - Pay anyway

    func testPayAnywayIsAskedOnceForTheSamePaymentAndNotedAtTheHandOver() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        let first = try await swipe(toAlice(), answers: [.payAnyway])
        XCTAssertTrue(first.goesOn)
        XCTAssertEqual(payments.list.first?.isAnotherMade, false, "not before the payment is approved")

        // The name of the contact loads between two swipes
        var payment = toAlice()
        payment.recipientName = "Alice"
        let again = try await swipe(payment, answers: [])
        XCTAssertTrue(again.goesOn)
        await flow.notePaidAnyway(payment, request: nil)
        XCTAssertEqual(payments.list.first?.isAnotherMade, true)

        // Another earlier payment, and another payment, are new questions
        let other = try await swipe(toAlice(address: "bcrt1qother"), answers: [.payAnyway])
        XCTAssertEqual(other.prompts.count, 1)
        source.drop(two, coins: [coin], to: "bcrt1qsecond", contact: alice, at: 2)
        await payments.refresh()
        let newer = try await swipe(toAlice(address: "bcrt1qother"), answers: [.cancel])
        XCTAssertEqual(newer.prompts.count, 1)
        XCTAssertFalse(newer.goesOn)
        XCTAssertNil(payments.list.first { $0.txid == two }.flatMap { $0.isAnotherMade ? $0 : nil })
    }

    /// The user has taken the request over, so that mark stays.
    func testTheNoteOfAPaymentThatWasNotMadeIsTakenBackAndThatOfAnEarlierOneStays() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        let request = try PaykitAllowanceFixtures.paymentRequest()
        _ = try await swipe(toAlice(), request: request, answers: [.payAnyway])
        await flow.notePaidAnyway(toAlice(), request: request)
        XCTAssertEqual(payments.list.map(\.isAnotherMade), [true])
        flow.takeBackNote()
        XCTAssertEqual(payments.list.map(\.isAnotherMade), [false])
        XCTAssertEqual(steps, ["manual"])

        do {
            try await flow.notePaidAnyway(toAlice(), request: nil) { throw CancellationError() }
            XCTFail("the review shows another payment")
        } catch is CancellationError {}
        XCTAssertEqual(payments.list.map(\.isAnotherMade), [false])

        await flow.notePaidAnyway(toAlice(), request: nil)
        // The next one is not made
        await flow.notePaidAnyway(toAlice(), request: nil)
        flow.takeBackNote()
        XCTAssertEqual(payments.list.map(\.isAnotherMade), [true])
        // Nor one that no question was asked about
        await flow.notePaidAnyway(toAlice(address: "bcrt1qother"), request: nil)
        flow.takeBackNote()
        XCTAssertEqual(payments.list.map(\.isAnotherMade), [true])
    }

    func testWhichErrorsSayThatAPaymentWasNotMade() {
        let refused = CancellationError()
        let cases: [(Error, isHandedOver: Bool, isSubmitted: Bool, wasNotMade: Bool)] = [
            (Bitkit.OnchainSendAttemptError.preDispatch(refused), false, false, true),
            (Bitkit.OnchainSendAttemptError.blocked(nil), false, false, true),
            (Bitkit.OnchainSendAttemptError.unresolved, false, false, false),
            (Bitkit.OnchainSendAttemptError.preDispatchCleanupFailed, false, false, false),
            (Bitkit.OnchainSendAttemptError.outcomeNotSaved, false, false, false),
            (refused, false, false, true),
            // Lightning: refused by the node, unclear, and failed after it was sent
            (Bitkit.PaykitPaymentRequestError.requestExpired, true, false, true),
            (URLError(.timedOut), true, false, false),
            (URLError(.timedOut), true, true, true),
            (refused, true, true, false),
        ]
        for (error, isHandedOver, isSubmitted, wasNotMade) in cases {
            XCTAssertEqual(
                EarlierPaymentFlow.wasNotMade(error, isHandedOver: isHandedOver, isSubmitted: isSubmitted), wasNotMade,
                "\(error) \(isHandedOver) \(isSubmitted)"
            )
        }
    }

    func testCancelAsksAgainAtTheNextSwipe() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        for _ in 0 ..< 2 {
            let (goesOn, prompts) = try await swipe(toAlice(), answers: [.cancel])
            XCTAssertFalse(goesOn)
            XCTAssertEqual(prompts.count, 1)
        }
        await flow.notePaidAnyway(toAlice(), request: nil)
        XCTAssertEqual(payments.list.first?.isAnotherMade, false)
        XCTAssertEqual(steps, [])
    }

    func testAnAnswerForAReviewThatChangedDoesNothing() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        for answer in [EarlierPaymentAlert.Answer.payAnyway, .sendAgain] {
            isCurrent = true
            let left = flow.alert.$prompt.compactMap { $0 }.sink { [unowned self] _ in isCurrent = false }
            let goesOn = try await swipe(toAlice(), answers: [answer]).goesOn
            left.cancel()
            XCTAssertFalse(goesOn)
        }
        XCTAssertEqual(steps, [])
    }

    // MARK: - Send again

    func testSendAgainIsCheckedBeforeThePinAndRightBeforeTheBroadcast() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        backend.onSendAgain = { [unowned self] txid, _ in
            steps.append("sent \(txid)")
            return .accepted(txid: txid)
        }
        let goesOn = try await swipe(toAlice(), answers: [.sendAgain]).goesOn
        XCTAssertFalse(goesOn, "the payment under review is not made")
        XCTAssertEqual(steps, [
            "authorize bcrt1qfirst 50000 false", "pin", "authorize bcrt1qfirst 50000 true", "sent \(one)", t("wallet__send_again_sent"),
            "activity \(one)",
        ])
        XCTAssertEqual(payments.list.first?.isAnotherMade, false)
    }

    func testAPaymentThatMayNotBeSentAgainAsksForNoPin() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        authorizeError = PaykitPaymentRequestError.requestUnavailable
        backend.onSendAgain = { _, _ in throw CancellationError() }
        _ = try await swipe(toAlice(), answers: [.sendAgain])
        XCTAssertEqual(steps, ["authorize bcrt1qfirst 50000 false", t("other__try_again")])
    }

    /// The person would be paid twice: once through the request under review, by an allowance, and once by the earlier payment.
    func testTheRequestUnderReviewIsLeftToTheUserBeforeTheEarlierPaymentGoesOut() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        let request = try PaykitAllowanceFixtures.paymentRequest()
        backend.onSendAgain = { [unowned self] txid, _ in
            steps.append("sent")
            return .unknown(txid: txid)
        }
        _ = try await swipe(toAlice(), request: request, answers: [.sendAgain])
        XCTAssertEqual(steps, [
            "authorize bcrt1qfirst 50000 false", "pin", "manual", "authorize bcrt1qfirst 50000 true", "sent", t("wallet__send_again_unknown"),
            "activity \(one)",
        ])

        steps = []
        refusesManual = PaykitAllowanceError.paymentAlreadyRecorded
        _ = try await swipe(toAlice(), request: request, answers: [.sendAgain])
        XCTAssertEqual(steps, [
            "authorize bcrt1qfirst 50000 false", "pin", "manual", t("subscriptions__allowance_request_already_paid"), "close",
        ])

        steps = []
        refusesManual = PaykitAllowanceError.unavailable
        _ = try await swipe(toAlice(), request: request, answers: [.sendAgain])
        XCTAssertEqual(steps, ["authorize bcrt1qfirst 50000 false", "pin", "manual", t("other__try_again")])

        // Paid anyway, the request is left to the user too, and a failure of that does not stop the payment
        steps = []
        _ = try await swipe(toAlice(), request: request, answers: [.payAnyway])
        await flow.notePaidAnyway(toAlice(), request: request)
        XCTAssertEqual(steps, ["manual"])
        XCTAssertEqual(payments.list.first?.isAnotherMade, true)
    }

    func testEachRefusalOfSendAgainHasItsText() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        let refusals: [(Error, String)] = [
            (PreparedOnchainSendNotSubmitted(underlying: OnchainSendAttemptError.retryUnavailable), "wallet__send_again_not_dropped"),
            (PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.InputsAlreadySpent), "wallet__send_again_coins_spent"),
            (OnchainSendAttemptError.retryRefused(reason: "missingInputs"), "wallet__send_again_refused"),
            (OnchainWalletError.Connection(reason: "refused"), "wallet__send_again_failed"),
        ]
        for (error, key) in refusals {
            steps = []
            backend.onSendAgain = { _, _ in throw error }
            _ = try await swipe(toAlice(), answers: [.sendAgain])
            XCTAssertEqual(steps.last, t(key), key)
        }

        // Another payment has to go first, so the way to it is offered
        source.drop(two, coins: [coin], to: "bcrt1qparent", at: 0)
        steps = []
        backend.onSendAgain = { [two] _, _ in
            throw PreparedOnchainSendNotSubmitted(underlying: OnchainWalletError.ParentTransactionDropped(parentTxid: two))
        }
        let prompts = try await swipe(toAlice(), answers: [.sendAgain, .view]).prompts
        XCTAssertEqual(prompts.last, EarlierPaymentAlert.Prompt(text: t("wallet__send_error_parent_dropped"), answers: [.view]))
        XCTAssertEqual(steps.last, "activity \(two)")
    }

    func testThePaymentSentAgainBringsItsRequestAndEveryVersion() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        source.drop(two, coins: [coin], to: "bcrt1qfirst", contact: alice, replaces: one, at: 2)
        paidBy = (PaykitPaymentRequest.ID(paymentRequestId: "r1", counterparty: alice), bob)
        let found = await earlierPayments.question(before: toAlice(), contactName: { _ in nil })
        let question = try XCTUnwrap(found)
        XCTAssertEqual(question.txid, two)
        var asked: OnchainSendAttempt?
        try await earlierPayments.checkSendAgain(question) { payment, _ in
            asked = payment.attempt
            return nil
        }
        XCTAssertEqual(asked?.requestId, paidBy?.id)
        XCTAssertEqual(asked?.recoveryContext?.paymentIdentity, bob)
        XCTAssertEqual(asked?.candidateTxids, [one, two])
    }

    // MARK: - Refused by the wallet

    private func refusal(_ kind: Bitkit.OnchainError.Kind, isFromSavings: Bool = true) async -> EarlierPaymentFlow.Refusal? {
        await flow.refusal(
            of: OnchainSendAttemptError.preDispatch(Bitkit.OnchainError(kind)),
            for: toAlice(address: "bcrt1qfirst", isFromSavings: isFromSavings), contactName: { _ in nil }
        )
    }

    /// The wallet learned of the dropped payment only when it prepared this one.
    func testARefusalBecauseOfAnEarlierPaymentAsksAboutThatOneWithoutPayAnyway() async {
        _ = await payments.known()
        for state in [OnchainBroadcastEntry.State.dropped, .unknown] {
            source.entries = []
            source.drop(one, coins: [coin], to: "bcrt1qfirst", state: state)
            let kind: Bitkit.OnchainError.Kind = state == .dropped ? .droppedPayment(txid: one.uppercased()) : .unsettledPayment(txid: one)
            guard case let .earlierPayment(question) = await refusal(kind) else { return XCTFail("not asked, \(state)") }
            XCTAssertEqual(question.prompt(amountText: { "\($0)" }).answers, state == .dropped ? [.sendAgain] : [.view])
        }
        let ofAnother = await refusal(.droppedPayment(txid: two))
        XCTAssertNil(ofAnother, "it is settled by now")
        let fromElsewhere = await refusal(.droppedPayment(txid: one), isFromSavings: false)
        XCTAssertNil(fromElsewhere)
    }

    /// It cannot be sent again, so the question would lead nowhere. A coin of a type that is off is not lost.
    func testARefusalBecauseOfAPaymentThatLostACoinAsksNothing() async {
        source.drop(one, coins: [coin], to: "bcrt1qfirst")
        source.drop(coin.txid, coins: [], to: "bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080")
        source.entries?.removeLast()
        backend.monitored = [.taproot]
        var refused = await refusal(.droppedPayment(txid: one))
        XCTAssertNotNil(refused)

        backend.monitored = [.nativeSegwit]
        refused = await refusal(.droppedPayment(txid: one))
        XCTAssertNil(refused)

        backend.outputs = [OnchainUtxo(outpoint: coin, valueSats: 50300)]
        refused = await refusal(.droppedPayment(txid: one))
        XCTAssertNotNil(refused)
    }

    func testARefusedRateIsShownWithTheOneThatWorks() async throws {
        let refused = await refusal(.feeRateTooLow(minSatsPerVByte: 4, minSatPerKwu: 1000))
        let shown = try XCTUnwrap(refused)
        try await flow.show(shown, of: toAlice(), request: nil, review: review)
        XCTAssertEqual(raisedFee?.minFeeRate, 4)

        // Asked again only when that rate cannot be chosen, as the earlier payment is then the way on
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        for (canChoose, questions) in [(true, 0), (false, 1)] {
            flow.forgetAnswer()
            _ = try await swipe(toAlice(), answers: [.payAnyway])
            canChooseRate = canChoose
            try await flow.show(shown, of: toAlice(), request: nil, review: review)
            let prompts = try await swipe(toAlice(), answers: questions == 0 ? [] : [.cancel]).prompts
            XCTAssertEqual(prompts.count, questions)
        }
        for kind in [Bitkit.OnchainError.Kind.insufficientFunds, .coinsNotWorthFee, .tooManyUnconfirmed] {
            let other = await refusal(kind)
            XCTAssertNil(other, "\(kind)")
        }
        let handedOver = await flow.refusal(
            of: Bitkit.OnchainError(.feeRateTooLow(minSatsPerVByte: 4, minSatPerKwu: 1000)), for: toAlice(), contactName: { _ in nil }
        )
        XCTAssertNil(handedOver, "only what was not handed over can be swiped again")
    }

    // MARK: - Replace

    private func prepared(_ coins: [OnchainOutpoint]) -> Bitkit.PreparedOnchainSend {
        Bitkit.PreparedOnchainSend(txid: two, inputs: coins, recipientAmountSats: 50000) { .unknown(txid: "") }
    }

    func testAPaymentWithTheSameCoinsReplacesTheEarlierOneAndNotesItBeforeItIsHandedOver() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        paidBy = (PaykitPaymentRequest.ID(paymentRequestId: "r1", counterparty: alice), bob)
        let (goesOn, prompts) = try await swipe(toAlice(), spending: [coin], answers: [.replace])
        XCTAssertTrue(goesOn)
        XCTAssertEqual(prompts, [EarlierPaymentAlert.Prompt(
            text: t("wallet__send_replace_prompt_text", variables: ["amount": "50000 sats", "recipient": "Alice"]), answers: [.sendAgain, .replace]
        )])
        await flow.notePaidAnyway(toAlice(), request: nil)
        XCTAssertEqual(payments.list.map(\.isReplaced), [false], "it is not prepared yet")
        try await flow.onPrepared(prepared([coin]), for: toAlice())
        XCTAssertEqual(payments.list.map(\.isReplaced), [true])
        XCTAssertEqual(payments.list.map(\.isAnotherMade), [false], "only one of the two can go through")
    }

    /// The user agreed that only one of the two goes through.
    func testAPaymentThatDoesNotReplaceTheEarlierOneIsNotSent() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        let other = OnchainOutpoint(txid: String(repeating: "d4", count: 32), vout: 1)
        for isLast in [false, true] {
            _ = try await swipe(toAlice(), spending: [coin], answers: [.replace])
            do {
                try await flow.onPrepared(prepared([other]), for: toAlice())
                XCTFail("sent")
            } catch is EarlierPaymentNotReplaced {}
            XCTAssertEqual(payments.list.map(\.isReplaced), [false])
            XCTAssertEqual(flow.triesToReplaceAgain(isMaxAmount: false), !isLast)
        }

        var payment = toAlice()
        payment.mayReplace = false
        let prompts = try await swipe(payment, spending: [coin], answers: [.payAnyway]).prompts
        XCTAssertEqual(prompts.first?.answers, [.sendAgain, .payAnyway])
        try await flow.onPrepared(prepared([other]), for: payment)
    }

    /// Sending the earlier one again can fail for its old fee. Another payment to its address can then only replace it.
    func testAPaymentToTheSameAddressReplacesTheEarlierOneOrIsNotSent() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst")
        let payment = OnchainNewPayment(address: "BCRT1QFIRST", isFromSavings: true)
        let other = OnchainOutpoint(txid: String(repeating: "d4", count: 32), vout: 1)
        let (goesOn, prompts) = try await swipe(payment, spending: [other, coin], answers: [.replace])
        XCTAssertTrue(goesOn)
        XCTAssertEqual(prompts, [EarlierPaymentAlert.Prompt(
            text: t("wallet__send_replace_prompt_text", variables: ["amount": "50000 sats", "recipient": "bcrt1qfirst"]),
            answers: [.sendAgain, .replace]
        )])
        do {
            try await flow.onPrepared(prepared([other]), for: payment)
            XCTFail("sent")
        } catch is EarlierPaymentNotReplaced {}
        XCTAssertEqual(payments.list.map(\.isReplaced), [false])
        try await flow.onPrepared(prepared([other, coin]), for: payment)
        XCTAssertEqual(payments.list.map(\.isReplaced), [true])
    }

    func testAPaymentToTheSameAddressWithoutACoinOfTheEarlierOneIsNotOffered() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst")
        let other = OnchainOutpoint(txid: String(repeating: "d4", count: 32), vout: 1)
        var payment = OnchainNewPayment(address: "bcrt1qfirst", isFromSavings: true)
        for (coins, mayReplace) in [([other], true), ([coin], false)] {
            payment.mayReplace = mayReplace
            let prompts = try await swipe(payment, spending: coins, answers: [.cancel]).prompts
            XCTAssertEqual(prompts.first?.answers, [.sendAgain])
        }
    }

    func testASendOfEverythingHasNoOtherCoinsToTry() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        _ = try await swipe(toAlice(), spending: [coin], answers: [.replace])
        XCTAssertFalse(flow.triesToReplaceAgain(isMaxAmount: true))
    }

    /// The two answers promise different things.
    func testAnAnswerCountsOnlyWhileThePaymentReplacesAsItSaid() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        _ = try await swipe(toAlice(), answers: [.payAnyway])
        let prompts = try await swipe(toAlice(), spending: [coin], answers: [.replace]).prompts
        XCTAssertEqual(prompts.count, 1)
    }

    func testAPaymentFromElsewhereReplacesNothing() async throws {
        source.drop(one, coins: [coin], to: "bcrt1qfirst", contact: alice)
        let prompts = try await swipe(toAlice(isFromSavings: false), spending: [coin], answers: [.payAnyway]).prompts
        XCTAssertEqual(prompts.first?.answers, [.sendAgain, .payAnyway])
    }

    // MARK: - Transfers

    func testATransferIsAskedAboutOnceWhileAnEarlierOneCanStillGoThrough() async {
        source.drop(one, coins: [coin], to: "bcrt1qexit")
        source.activities[one]?.isTransfer = true
        let transfer = EarlierTransferFlow(earlierPayments: earlierPayments)
        var answer = EarlierPaymentAlert.Answer.view
        var prompts: [EarlierPaymentAlert.Prompt] = []
        let asked = transfer.alert.$prompt.compactMap { $0 }.sink { prompt in
            prompts.append(prompt)
            Task { @MainActor in transfer.alert.answer(answer) }
        }
        defer { asked.cancel() }
        func confirm() async -> Bool {
            do {
                try await transfer.check(
                    isFromSavings: true, amountText: { "\($0) sats" }, showPending: { _ in XCTFail("it is closed") },
                    showActivity: { [unowned self] in steps.append("activity \($0.txId)") }
                )
                return true
            } catch {
                return false
            }
        }
        var goesOn = await confirm()
        XCTAssertFalse(goesOn)
        XCTAssertEqual(steps, ["activity \(one)"])
        XCTAssertEqual(prompts, [EarlierPaymentAlert.Prompt(
            text: t("lightning__transfer_earlier_text", variables: ["amount": "50000 sats"]), answers: [.view, .transferAnyway]
        )])

        answer = .transferAnyway
        goesOn = await confirm()
        XCTAssertTrue(goesOn)
        goesOn = await confirm()
        XCTAssertTrue(goesOn)
        XCTAssertEqual(prompts.count, 2, "the second swipe after new fees does not ask again")
    }

    func testATransferBlockedByAnOpenSendOpensItsPaymentPending() async {
        let app = AppViewModel()
        addTeardownBlock { @MainActor in ToastWindowManager.shared.hideToast() }
        for (error, opened) in [
            (Bitkit.OnchainSendAttemptError.blocked(nil), 1), (Bitkit.OnchainSendAttemptError.unresolved, 0), (CancellationError(), 0),
        ] as [(Error, Int)] {
            var pending = 0
            await SpendingConfirm.showFailure(error, app: app) { pending += 1 }
            XCTAssertEqual(pending, opened, "\(error)")
        }
    }
}
