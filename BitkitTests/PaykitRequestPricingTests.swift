@testable import Bitkit
import Foundation
import Paykit
import XCTest

final class PaykitRequestPricingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let savings = PaykitBitcoin.onchainIdentifiers()[0]
    private let spending = PaykitBitcoin.lightningBolt11
    private let usdt = PaykitUsdt.identifier

    func testSubscriptionMethodsRespectSelectionAndAvailability() {
        let available = [savings, spending, usdt]
        XCTAssertEqual(PaykitRequestPricing.subscriptionEndpoints(requested: .btc, available: available, selected: [spending, usdt]), [spending])
        XCTAssertEqual(PaykitRequestPricing.subscriptionEndpoints(requested: .btc, available: available, selected: [savings]), [savings])
        XCTAssertEqual(PaykitRequestPricing.subscriptionEndpoints(requested: .usd, available: available, selected: available), [usdt])
        XCTAssertTrue(PaykitRequestPricing.subscriptionEndpoints(requested: .btc, available: available, selected: []).isEmpty)
        XCTAssertTrue(PaykitRequestPricing.subscriptionEndpoints(requested: .usd, available: [savings, spending], selected: [usdt]).isEmpty)
    }

    func testSubscriptionsKeepOnePaymentCurrencyAcrossBillingPeriods() throws {
        let available = [savings, spending, usdt]
        for (asset, endpoints) in [(PaykitAsset.btc, [savings, spending]), (.usd, [usdt])] {
            let selected = PaykitRequestPricing.subscriptionEndpoints(requested: asset, available: available)
            XCTAssertEqual(selected, endpoints)
            XCTAssertTrue(PaykitRequestPricing.subscriptionEndpoints(requested: asset, available: available.filter { !endpoints.contains($0) })
                .isEmpty)
            let rates = try PaykitRequestPricing.rates(requested: asset, endpoints: selected, market: nil, at: now)
            XCTAssertEqual(rates, asset == .btc ? [] : [ConversionRate(asset: "usdt", value: "1")], "No market rate is ever needed")
        }
        XCTAssertTrue(PaykitRequestPricing.subscriptionEndpoints(requested: .usdt, available: available).isEmpty)
    }

    func testRatesAreRequiredOnlyWhenIssuingBitcoinConversions() throws {
        XCTAssertEqual(try PaykitRequestPricing.rates(requested: .usd, endpoints: [usdt], market: nil, at: now),
                       [ConversionRate(asset: "usdt", value: "1")])
        XCTAssertThrowsError(try PaykitRequestPricing.rates(requested: .btc, endpoints: [usdt], market: nil, at: now))
        let stale = PaykitExchangeRate(price: "100000", timestamp: now.addingTimeInterval(-601))
        XCTAssertThrowsError(try PaykitRequestPricing.rates(requested: .btc, endpoints: [usdt], market: stale, at: now))
    }
}
