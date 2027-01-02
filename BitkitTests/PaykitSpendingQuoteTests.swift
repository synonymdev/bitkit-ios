@testable import Bitkit
import BitkitCore
import XCTest

final class PaykitSpendingQuoteTests: XCTestCase {
    private let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
    private struct Refused: Error {}

    func testSparksFeeIsQuotedElseTheSwapsOwnWithItsRouting() async {
        let spark = await quote(sparkSats: 1710, sparkFee: { 210 }, swap: { XCTFail("Spark pays it"); return nil })
        XCTAssertEqual(spark, .fee(sats: 210, swapProvider: nil))

        let swapFee = PaykitSpendingQuote.fee(
            sats: PubkySwapsRouteService.reviewedFeeSats(sats: 1500, debitSats: 1900), swapProvider: "provider"
        )
        let short = await quote(sparkSats: 1709, sparkFee: { 210 }, swap: { self.swap(debitSats: 1900) })
        XCTAssertEqual(short, swapFee, "Spark's balance doesn't cover its fee")
        let refused = await quote(sparkSats: 5000, sparkFee: { throw Refused() }, swap: { self.swap(debitSats: 1900) })
        XCTAssertEqual(refused, swapFee)
        let unavailable = await quote(sparkSats: 0, sparkFee: { XCTFail("Spark can't withdraw"); return 0 }, swap: { self.swap(debitSats: 1900) })
        XCTAssertEqual(unavailable, swapFee)
    }

    func testABalanceTooLowIsToldApartFromNoRoute() async {
        let short = await quote(sats: 6000, lightningSats: 5000, sparkSats: 5000)
        XCTAssertEqual(short, .balanceShort)
        let shortOfTheFee = await quote(lightningSats: 5000, sparkSats: 1600, sparkFee: { 210 })
        XCTAssertEqual(shortOfTheFee, .balanceShort)
        let noRoute = await quote(lightningSats: 5000, sparkSats: 0)
        XCTAssertEqual(noRoute, .noRoute)
        let noSwap = await quote(sparkSats: 5000, sparkFee: { throw Refused() }, swap: { throw Refused() })
        XCTAssertEqual(noSwap, .noRoute)
        let notAnAddress = await quote(address: "lnbc1", sparkSats: 5000, sparkFee: { 210 })
        XCTAssertEqual(notAnAddress, .noRoute)
    }

    func testNothingIsQuotedWhileAnEarlierWithdrawalSettles() async {
        let settling = await quote(
            sparkSats: 5000, isWithdrawalSettling: true,
            sparkFee: { XCTFail("Spark takes one withdrawal at a time"); return 210 },
            swap: { XCTFail("A swap could pay the same contact twice"); return self.swap(debitSats: 1900) }
        )
        XCTAssertEqual(settling, .withdrawalSettling)
        let short = await quote(sats: 6000, sparkSats: 5000, isWithdrawalSettling: true)
        XCTAssertEqual(short, .balanceShort, "A short balance names itself first")
    }

    func testAClosedReviewAsksTheSwapForNoQuote() async {
        let closed = await Task {
            await quote(
                sparkSats: 5000,
                sparkFee: { withUnsafeCurrentTask { $0?.cancel() }; throw Refused() },
                swap: { XCTFail("The review closed"); return nil }
            )
        }.value
        XCTAssertEqual(closed, .noRoute)
    }

    private func quote(
        address: String? = nil,
        sats: UInt64 = 1500,
        lightningSats: UInt64 = 5000,
        sparkSats: UInt64,
        isWithdrawalSettling: Bool = false,
        sparkFee: () async throws -> UInt64 = { throw Refused() },
        swap: () async throws -> PubkySwapRouteQuote? = { nil }
    ) async -> PaykitSpendingQuote {
        await PaykitSpendingQuote.quote(
            address: address ?? self.address, sats: sats, lightningSats: lightningSats,
            spark: .init(balanceSats: sparkSats, isWithdrawalSettling: isWithdrawalSettling), sparkFee: sparkFee, swap: swap
        )
    }

    private func swap(debitSats: UInt64) -> PubkySwapRouteQuote {
        PubkySwapRouteQuote(
            providerPubky: "provider", quoteId: "quote-1",
            endpoint: PaykitEndpoint(methodId: PaykitBitcoin.onchainIdentifier(address: address) ?? "", value: address),
            deliveredSat: 1500, lockSat: 1600, debitSat: debitSats, serviceFeeSat: 200, providerOnchainFeeSat: 100, claimFeeSat: 100,
            totalFeeSat: debitSats - 1500, atomicity: "", validUntilUnix: 0, providersQuoted: 1
        )
    }
}
