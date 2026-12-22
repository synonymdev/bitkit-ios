@testable import Bitkit
import Foundation
import Paykit
import XCTest

final class PaykitAmountTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var rate: PaykitExchangeRate {
        PaykitExchangeRate(price: "100000", timestamp: now)
    }

    func testEditorAmountsKeepCentsAndExactSubCentPrecisionWithoutChangingWireAmounts() throws {
        let cases: [(PaykitAsset, String, String)] = [
            (.usd, "150.50", "150.50"), (.usdt, "150.50", "150.50"), (.usdt, "1", "1.00"),
            (.usdt, "0.000001", "0.000001"), (.usdt, "18446744073709.551615", "18446744073709.551615"),
            (.btc, "0.00000001", "0.00000001"),
        ]
        for (asset, value, expected) in cases {
            let amount = try PaykitAmount(asset: asset, value: value)
            XCTAssertEqual(amount.inputValue, expected)
            XCTAssertEqual(try PaykitAmount(asset: asset, value: amount.inputValue), amount)
        }
        XCTAssertEqual(try PaykitAmount(asset: .usdt, value: "150.50").value, "150.5")
    }

    func testDollarAmountsKeepCentsAndExactTokenDigits() {
        for (asset, value, expected): (String, String, String) in [
            ("usdt", "0.123456", "0.123456"), ("usdt", "0.000001", "0.000001"),
            ("usdt", "150.50", "150.50"), ("usdt", "1234.567891", "1,234.567891"),
            ("usdt", "18446744073709.551615", "18,446,744,073,709.551615"), ("usd", "150.50", "150.50"),
            ("usd", "0.01", "0.01"), ("usd", "1234.56", "1,234.56"), ("usd", "0", "0.00"), ("usdt", "0", "0.00"),
        ] {
            for identifier in ["en_US", "de_DE", "nl_NL", "fr_FR"] {
                let amount = Amount(asset: asset, value: value)
                XCTAssertEqual(PaykitAmountText.dollarText(amount, locale: Locale(identifier: identifier)), expected, identifier)
            }
        }
        for unreadable in [
            Amount(asset: "usd", value: "1.234"), Amount(asset: "usdt", value: "garbage"), Amount(asset: "eur", value: "5"),
            Amount(asset: "btc", value: "0.00000001"),
        ] {
            XCTAssertNil(PaykitAmountText.dollarText(unreadable), unreadable.value)
        }
    }

    func testAnotherAssetShowsItsGroupedValueAndCode() {
        let locale = Locale(identifier: "en_US")
        XCTAssertEqual(PaykitAmountText.assetText(Amount(asset: "usdt", value: "1234.50"), locale: locale), "1,234.5 USDT")
        XCTAssertEqual(PaykitAmountText.assetText(Amount(asset: "usdt", value: "0.000001"), locale: locale), "0.000001 USDT")
        XCTAssertEqual(PaykitAmountText.assetText(Amount(asset: "usdt", value: "garbage"), locale: locale), "garbage USDT")
        XCTAssertEqual(PaykitAmountText.assetText(Amount(asset: "usdt", value: "100abc"), locale: locale), "100abc USDT")
        XCTAssertEqual(PaykitAmountText.assetText(Amount(asset: "usdt", value: "1,234.50"), locale: locale), "1,234.50 USDT")
        let tiny = "0." + String(repeating: "0", count: 20) + "1"
        XCTAssertEqual(PaykitAmountText.assetText(Amount(asset: "usdt", value: tiny), locale: locale), tiny + " USDT")
        XCTAssertEqual(PaykitAmountText.assetText(Amount(asset: "usdt", value: "1234.5"), locale: Locale(identifier: "de_DE")), "1.234,5 USDT")
        let arabic = PaykitAmountText.assetText(Amount(asset: "usdt", value: "1234.5"), locale: Locale(identifier: "ar_EG"))
        XCTAssertFalse(arabic.contains { $0.isASCII && $0.isNumber }, "One numbering system for the whole value: \(arabic)")
        let huge = String(repeating: "9", count: 39)
        XCTAssertEqual(PaykitAmountText.assetText(Amount(asset: "usdt", value: huge), locale: locale), huge + " USDT")
    }

    func testConversionPreservesValueAndRoundsPaymentUnitsUpward() throws {
        let cases: [(PaykitAsset, String, PaykitAsset, String)] = [
            (.usd, "5", .usdt, "5"),
            (.usdt, "5.000001", .usd, "5.01"),
            (.btc, "0.00000001", .usdt, "0.001"),
            (.usd, "5", .btc, "0.00005"),
            (.usdt, "0.000001", .btc, "0.00000001"),
        ]
        for (source, value, target, expected) in cases {
            XCTAssertEqual(try PaykitAmount(asset: source, value: value).converted(to: target, rate: rate, at: now).value, expected)
        }
    }

    func testStaleMissingAndFutureRatesBlockOnlyBitcoinConversions() throws {
        let amount = try PaykitAmount(asset: .usd, value: "5")
        let invalidRates: [PaykitExchangeRate?] = [nil,
                                                   PaykitExchangeRate(price: "100000", timestamp: now.addingTimeInterval(-601)),
                                                   PaykitExchangeRate(price: "100000", timestamp: now.addingTimeInterval(1)),
                                                   PaykitExchangeRate(price: "0", timestamp: now), PaykitExchangeRate(price: "NaN", timestamp: now)]
        for invalid in invalidRates {
            XCTAssertThrowsError(try amount.converted(to: .btc, rate: invalid, at: now))
            XCTAssertEqual(try amount.converted(to: .usdt, rate: invalid, at: now).value, "5")
        }
        XCTAssertEqual(
            try amount.converted(to: .btc, rate: PaykitExchangeRate(price: "100000", timestamp: now.addingTimeInterval(-600)), at: now).value,
            "0.00005"
        )
    }

    func testParsingEnforcesPositiveExactDecimalsAndAtomicBounds() throws {
        for value in ["", "0", "-1", "+1", "1e2", "1,2", ".5", "5.", "0.0000001", "18446744073710"] {
            XCTAssertThrowsError(try PaykitAmount(asset: .usdt, value: value))
        }
        XCTAssertEqual(try PaykitAmount(asset: .usdt, value: "01.23000000").value, "1.23")
        XCTAssertEqual(try PaykitAmount(asset: .usdt, value: "18446744073709.551615").atomic, UInt64.max)
    }
}
