@testable import Bitkit
import BitkitCore
import XCTest

final class BoostFeeTests: XCTestCase {
    func testTheRecommendationForAReceivedPaymentIsNeverBelowTheMinimum() {
        var fee = makeFee(.received, value: 1_000_000)
        XCTAssertEqual(fee.rate, 0)
        fee.recommend(1)
        XCTAssertEqual(fee.rate, 2)
        XCTAssertFalse(fee.canLower)
        fee.lower()
        XCTAssertEqual(fee.rate, 2)

        fee.recommend(140)
        XCTAssertEqual(fee.rate, 140, "A large, cheap parent needs a high rate")
        XCTAssertFalse(fee.canRaise)
    }

    func testAReceivedPaymentIsRaisedToHalfItsValueOr100() {
        var small = makeFee(.received, value: 5000)
        small.recommend(9)
        small.edit()
        small.raise()
        XCTAssertEqual(small.rate, 10)
        XCTAssertFalse(small.canRaise, "2,500 sats are half of the payment")
        small.raise()
        XCTAssertEqual(small.rate, 10)

        var large = makeFee(.received, value: 1_000_000)
        large.recommend(99)
        large.raise()
        large.raise()
        XCTAssertEqual(large.rate, 100)
    }

    func testAReceivedPaymentIsNotLoweredToTheFeeItAlreadyPaid() {
        var fee = makeFee(.received, value: 1_000_000, paid: 1000)
        fee.recommend(5)
        fee.lower()
        XCTAssertEqual(fee.rate, 4)
        XCTAssertFalse(fee.canLower)
        fee.useRecommended()
        XCTAssertEqual(fee.rate, 5)
        XCTAssertNil(fee.edited)
    }

    func testASentPaymentKeepsItsRules() async throws {
        let wallet = ObservingBackend()
        wallet.cpfpRate = { _, _ in
            XCTFail("Only a child has this rate")
            return 0
        }
        var fee = makeFee(.sent, value: 1000, paid: 5000, rate: 8)
        let fast = try await BoostFee.recommendation(for: fee.activity, fastRate: 4, wallet: wallet)
        XCTAssertEqual(fast, 4)
        fee.recommend(fast)
        XCTAssertEqual(fee.rate, 10, "2 sat/vB more than the original")
        XCTAssertFalse(fee.canLower)
        XCTAssertTrue(fee.canRaise, "Neither its value nor its fee limits it")
        fee.recommend(11)
        XCTAssertTrue(fee.canLower)
        fee.recommend(500)
        XCTAssertFalse(fee.canRaise)
    }

    func testASentPaymentWithoutAFastRateGets10() async throws {
        let rate = try await BoostFee.recommendation(for: makeFee(.sent, value: 1000).activity, fastRate: nil, wallet: ObservingBackend())
        XCTAssertEqual(rate, 10)
    }

    func testAnEditedRateStaysWhenTheRecommendationIsLoadedAgain() {
        var fee = makeFee(.received, value: 1_000_000)
        fee.recommend(20)
        fee.raise()
        fee.recommend(30)
        XCTAssertEqual(fee.rate, 21)
        fee.useRecommended()
        XCTAssertEqual(fee.rate, 30)
    }

    func testWithoutARateNothingIsRecommended() async {
        let wallet = ObservingBackend()
        wallet.cpfpRate = { _, own in
            XCTAssertNil(own)
            throw OnchainWalletError.FeeEstimateUnavailable
        }
        do {
            _ = try await BoostFee.recommendation(for: makeFee(.received, value: 1000).activity, fastRate: nil, wallet: wallet)
            XCTFail("There is no rate")
        } catch {
            guard case OnchainWalletError.FeeEstimateUnavailable = error else { return XCTFail("\(error)") }
        }
    }

    private func makeFee(_ type: PaymentType, value: UInt64, paid: UInt64 = 100, rate: UInt64 = 1) -> BoostFee {
        BoostFee(activity: OnchainActivity(
            walletId: WalletScope.default, id: "id", txType: type, txId: "txid", value: value, fee: paid, feeRate: rate,
            address: "bcrt1qaddress", confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [],
            isTransfer: false, doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil,
            createdAt: 1, updatedAt: 1, seenAt: nil
        ))
    }
}
