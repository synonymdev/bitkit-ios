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

    func testADollarRequestAsksForTheSameWholeSatsOnEveryBitcoinRail() throws {
        for price in ["100000", "97123.45", "63871.37", "12.5"] {
            let market = PaykitExchangeRate(price: price, timestamp: now)
            for cents: UInt64 in [1, 7, 99, 500, 1234, 999_999, 123_456_789] {
                let amount = PaykitAmount(asset: .usd, atomic: cents)
                let sats = try PaykitRequestPricing.sats(for: amount, market: market, at: now)
                let rates = try PaykitRequestPricing.rates(for: amount, sats: sats, endpoints: [savings, spending, usdt], market: market, at: now)
                XCTAssertEqual(rates.map(\.asset), ["btc", "usdt"])
                XCTAssertEqual(rates.last?.value, "1")
                let value = try XCTUnwrap(rates.first?.value)
                XCTAssertLessThanOrEqual(value.split(separator: ".").last?.count ?? 0, 18)
                XCTAssertEqual(try amount.quoted(to: .btc, multiplier: value).atomic, sats, "On-chain, \(cents) cents at \(price)")
                let rate = try XCTUnwrap(Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")))
                var msats = Decimal(cents) * rate * 1_000_000_000
                var rounded = Decimal()
                NSDecimalRound(&rounded, &msats, 0, .up)
                XCTAssertEqual(rounded, Decimal(sats) * 1000, "Lightning, \(cents) cents at \(price)")
            }
        }
    }

    func testABitcoinRequestPricesOnlyUsdtAtTheMarketRate() throws {
        let market = PaykitExchangeRate(price: "97123.45", timestamp: now)
        let amount = PaykitAmount(asset: .btc, atomic: 1500)
        XCTAssertEqual(try PaykitRequestPricing.sats(for: amount, market: nil, at: now), 1500)
        XCTAssertEqual(try PaykitRequestPricing.rates(for: amount, sats: 1500, endpoints: [savings, spending], market: nil, at: now), [])
        XCTAssertEqual(
            try PaykitRequestPricing.rates(for: amount, sats: 1500, endpoints: [savings, spending, usdt], market: market, at: now),
            [ConversionRate(asset: "usdt", value: "97123.45")]
        )
    }

    func testADollarRequestWithoutARateTakesOnlyUsdt() throws {
        let amount = PaykitAmount(asset: .usd, atomic: 500)
        let stale = PaykitExchangeRate(price: "100000", timestamp: now.addingTimeInterval(-601))
        for market in [nil, stale] {
            XCTAssertThrowsError(try PaykitRequestPricing.sats(for: amount, market: market, at: now)) {
                XCTAssertEqual($0 as? PaykitAmountError, .rateUnavailable)
            }
            XCTAssertEqual(try PaykitRequestPricing.rates(for: amount, sats: 0, endpoints: [usdt], market: market, at: now),
                           [ConversionRate(asset: "usdt", value: "1")])
        }
    }

    func testARequestOffersTheMethodsItsAmountAllows() {
        func options(sats: UInt64?, usdtRate: Bool = true, lightning: Bool = true, usdt: Bool = true) -> [PaykitPaymentOption] {
            PaymentRequestEndpoints.available(sats: sats, canPriceUsdt: usdtRate, canReceiveLightning: lightning, isUsdtEnabled: usdt)
        }
        let dust = UInt64(Env.dustLimit)
        XCTAssertEqual(options(sats: dust), [.savings, .spending, .usdt])
        XCTAssertEqual(options(sats: dust - 1), [.spending, .usdt])
        XCTAssertEqual(options(sats: dust, lightning: false), [.savings, .usdt])
        XCTAssertEqual(options(sats: dust, usdt: false), [.savings, .spending])
        // Without a rate, a dollar amount can be asked for in USDT only, and one in bitcoin only in bitcoin.
        XCTAssertEqual(options(sats: nil), [.usdt])
        XCTAssertEqual(options(sats: dust, usdtRate: false), [.savings, .spending])
        XCTAssertEqual(options(sats: nil, usdt: false), [.savings, .spending], "Sending says why it can't")
        XCTAssertEqual(options(sats: dust - 1, usdtRate: false, lightning: false), [.usdt])
    }

    func testOnlyARequestThatOffersOnChainHasAnAddressMadeAhead() {
        func starts(_ amount: PaykitAmount, accepted: [String]? = nil, market: PaykitExchangeRate? = nil, usdt: Bool = true) -> Bool {
            let draft = PaykitPaymentRequestDraft(amount: amount, acceptedPaymentEndpointIdentifiers: accepted, note: "", expiresAt: now)
            return PaymentRequestEndpoints.startsWithOnchain(draft, market: market, at: now, isUsdtEnabled: usdt)
        }
        let noAmount = PaykitAmount(asset: .btc, atomic: 0)
        let dust = UInt64(Env.dustLimit)
        XCTAssertTrue(starts(noAmount), "The amount isn't known yet")
        XCTAssertTrue(starts(noAmount, accepted: [savings, usdt]))
        XCTAssertFalse(starts(noAmount, accepted: [spending, usdt]), "Savings is switched off")
        XCTAssertTrue(starts(PaykitAmount(asset: .btc, atomic: dust)))
        XCTAssertFalse(starts(PaykitAmount(asset: .btc, atomic: dust - 1)))
        let market = PaykitExchangeRate(price: "100000", timestamp: now)
        XCTAssertFalse(starts(PaykitAmount(asset: .usd, atomic: 1), market: market))
        XCTAssertTrue(starts(PaykitAmount(asset: .usd, atomic: 500), market: market))
        XCTAssertFalse(starts(PaykitAmount(asset: .usd, atomic: 500)), "Without a rate it can be asked for in USDT only")
        XCTAssertTrue(starts(PaykitAmount(asset: .usd, atomic: 500), usdt: false), "Every method stays, and sending says why it can't")

        // As the request is sent.
        XCTAssertEqual(PaymentRequestEndpoints.offered([.savings, .spending], accepted: nil), [.savings, .spending])
        XCTAssertEqual(PaymentRequestEndpoints.offered([.savings, .spending], accepted: [spending, usdt]), [.spending])
        XCTAssertEqual(PaymentRequestEndpoints.offered([.savings, .spending], accepted: []), [])
    }

    func testRatesAreRequiredOnlyWhenIssuingBitcoinConversions() throws {
        XCTAssertEqual(try PaykitRequestPricing.rates(requested: .usd, endpoints: [usdt], market: nil, at: now),
                       [ConversionRate(asset: "usdt", value: "1")])
        XCTAssertThrowsError(try PaykitRequestPricing.rates(requested: .btc, endpoints: [usdt], market: nil, at: now))
        let stale = PaykitExchangeRate(price: "100000", timestamp: now.addingTimeInterval(-601))
        XCTAssertThrowsError(try PaykitRequestPricing.rates(requested: .btc, endpoints: [usdt], market: stale, at: now))
    }
}
