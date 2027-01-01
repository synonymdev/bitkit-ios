@testable import Bitkit
import XCTest

final class OnchainRefusalTests: XCTestCase {
    private let txid = String(repeating: "a1", count: 32)
    private let context = OnchainSendAttempt(
        id: UUID(), walletId: "w", requestId: nil, orderId: nil, address: "bcrt1qto", amountSats: 1234, isMaxAmount: false, status: .unknown,
        txid: String(repeating: "b2", count: 32)
    )

    private func kinds() -> [Bitkit.OnchainError.Kind] {
        [
            .replacementFeeTooLow(minSatsPerVByte: 13, minSatPerKwu: 3001), .feeRateTooLow(minSatsPerVByte: 2, minSatPerKwu: 500),
            .unsettledPayment(txid: txid), .droppedPayment(txid: txid), .parentDropped(txid: txid), .tooManyUnconfirmed, .coinsNotWorthFee,
            .mayFundChannel, .coinsSpent, .coinsChanged, .gone, .refused(reason: "missingInputs"), .insufficientFunds, .connection, .other,
        ]
    }

    func testEachReasonHasItsText() {
        let expected: [(send: String?, retry: String?, again: String?)] = [
            ("wallet__send_fee_minimum", "wallet__send_retry_fee_minimum", nil),
            ("wallet__send_fee_too_low", "wallet__send_fee_too_low", nil),
            ("wallet__send_error_address_unsettled", "wallet__send_retry_address_unsettled", nil),
            ("wallet__send_error_address_unsettled", "wallet__send_retry_address_dropped", nil),
            ("wallet__send_error_parent_dropped", "wallet__send_error_parent_dropped", "wallet__send_error_parent_dropped"),
            ("wallet__send_error_unconfirmed_chain", "wallet__send_error_unconfirmed_chain", nil),
            ("wallet__send_error_coins_not_worth_fee", "wallet__send_error_coins_not_worth_fee", nil),
            (nil, "wallet__send_retry_fee_fixed", nil),
            (nil, nil, "wallet__send_again_coins_spent"),
            (nil, nil, "wallet__send_again_later"),
            (nil, nil, "wallet__send_again_not_dropped"),
            ("wallet__onchain_rejected", "wallet__send_again_refused", "wallet__send_again_refused"),
            (nil, nil, nil), (nil, nil, nil), (nil, nil, nil),
        ]
        for (kind, texts) in zip(kinds(), expected) {
            let error = Bitkit.OnchainError(kind)
            XCTAssertEqual(error.refusalOnSend?.key, texts.send, "\(kind)")
            XCTAssertEqual(error.refusalOnRetry?.key, texts.retry, "\(kind)")
            XCTAssertEqual(error.refusalOnSendAgain?.key, texts.again, "\(kind)")
        }
    }

    func testTheFailureScreenNamesTheReasonOfAPaymentThatWasNotHandedOver() {
        let reason = Bitkit.OnchainError(.tooManyUnconfirmed)
        XCTAssertEqual(sendFailureMessage(for: OnchainSendAttemptError.preDispatch(reason)), t("wallet__send_error_unconfirmed_chain"))
        XCTAssertEqual(sendFailureMessage(for: reason), t("wallet__payment_failed_description"))
    }

    func testTheNamedRateIsInTheText() throws {
        let refusal = try XCTUnwrap(Bitkit.OnchainError(.replacementFeeTooLow(minSatsPerVByte: 13, minSatPerKwu: 3001)).refusalOnSend)
        XCTAssertEqual(refusal.minFeeRate, 13)
        XCTAssertTrue(refusal.text.contains("13 sat/vB"), refusal.text)
        XCTAssertFalse(refusal.text.contains("{"), refusal.text)
    }

    /// The first copy of the payment can still go through.
    func testNoTextOfARetrySaysThatNothingWasSent() {
        for kind in kinds() {
            for text in [Bitkit.OnchainError(kind).refusalOnRetry?.text, Bitkit.OnchainError(kind).refusalOnSendAgain?.text].compactMap({ $0 }) {
                XCTAssertFalse(text.localizedCaseInsensitiveContains("nothing was sent"), text)
            }
        }
    }

    func testNoRetryIsOfferedWhileAnotherPaymentStandsInItsWay() {
        func offers(_ kind: Bitkit.OnchainError.Kind) -> Bool {
            SendPendingScreen.offersRetry(
                retryable, isSparkExitFunding: false, releaseOffered: false, refusal: Bitkit.OnchainError(kind).refusalOnRetry
            )
        }
        XCTAssertFalse(offers(.unsettledPayment(txid: txid)))
        XCTAssertFalse(offers(.droppedPayment(txid: txid)))
        XCTAssertFalse(offers(.parentDropped(txid: txid)))
        XCTAssertTrue(offers(.replacementFeeTooLow(minSatsPerVByte: 13, minSatPerKwu: 3001)))
        XCTAssertTrue(offers(.other))
    }

    /// The user may stay on Payment Pending until the payment in the way confirms or is found again.
    func testARefusalOfARetryEndsWithThePaymentThatStoodInItsWay() throws {
        let refusal = try XCTUnwrap(Bitkit.OnchainError(.unsettledPayment(txid: txid.uppercased())).refusalOnRetry)
        let earlier = OnchainOpenPayment(txids: [txid], txid: txid, state: .unknown, source: .entry)
        let refused = SendPendingScreen.RefusedRetry(attemptId: UUID(), refusal: refusal, earlier: nil, openPayments: [earlier])
        XCTAssertTrue(refused.isEarlierOpen)
        XCTAssertTrue(refused.stands(with: [earlier]))
        XCTAssertFalse(refused.stands(with: []))

        // Nothing tells when a payment ends that is not in the list, so that one does not take the retry away
        let unlisted = SendPendingScreen.RefusedRetry(attemptId: UUID(), refusal: refusal, earlier: nil, openPayments: [])
        XCTAssertFalse(unlisted.isEarlierOpen)
        XCTAssertTrue(unlisted.stands(with: []))
    }

    /// The payment in the way can be one that is open only since the list was read.
    func testARefusalOfARetryReadsTheListBeforeItSaysWhatStandsInTheWay() async throws {
        let refusal = try XCTUnwrap(Bitkit.OnchainError(.unsettledPayment(txid: txid)).refusalOnRetry)
        let source = OpenPaymentsSource()
        let payments = OnchainOpenPayments(environment: source.environment, defaults: MemoryDefaults())
        await payments.refresh()
        source.drop(txid, coins: [], to: "bcrt1qearlier")
        let refused = await SendPendingScreen.RefusedRetry.after(refusal, of: UUID(), earlier: nil, openPayments: payments)
        XCTAssertTrue(refused.isEarlierOpen)

        source.entries = []
        await payments.refresh()
        XCTAssertFalse(refused.stands(with: payments.list), "Retry is back")

        // Ended by the time of the read, so it does not take Retry away
        let ended = await SendPendingScreen.RefusedRetry.after(refusal, of: UUID(), earlier: nil, openPayments: payments)
        XCTAssertFalse(ended.isEarlierOpen)
    }

    private var retryable: OnchainSendAttempt {
        var attempt = context
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainOutpoint(txid: txid, vout: 0)], satsPerVbyte: 2, paymentIdentity: nil, candidateTxids: [context.txid ?? ""]
        )
        return attempt
    }

    func testARateTheWalletNamesCanBeChosen() {
        XCTAssertEqual(SendFeeCustom.highestRate(limit: 30, named: nil), 30)
        XCTAssertEqual(SendFeeCustom.highestRate(limit: 30, named: 13), 30)
        XCTAssertEqual(SendFeeCustom.highestRate(limit: 30, named: 47), 47)
        XCTAssertEqual(SendFeeCustom.highestRate(limit: 30, named: 1000), 30)
        XCTAssertEqual(SendFeeCustom.firstRate(5, named: 13), 13)
        XCTAssertEqual(SendFeeCustom.firstRate(20, named: 13), 20)
    }
}
