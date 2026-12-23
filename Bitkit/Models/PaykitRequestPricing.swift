import Foundation
import Paykit

/// What a one-time request from this wallet asks for and how it can be paid.
struct PaykitRequestOffer: Equatable {
    let price: PaykitAmount
    /// The whole sats its invoice and address expect, 0 when it takes no bitcoin.
    let sats: UInt64
    let endpoints: [ListEndpoint]
    /// The fixed rates for endpoints of another asset than the price's.
    let rates: [ConversionRate]

    /// What it expects in USDT, rounded up as Paykit does, nil when it can't be paid in it.
    var usdtUnits: UInt64? {
        guard endpoints.contains(where: { $0.identifier == PaykitUsdt.identifier }) else { return nil }
        return rates.first { $0.asset == PaykitAsset.usdt.rawValue }.flatMap { try? price.quoted(to: .usdt, multiplier: $0.value).atomic }
    }

    /// Whether every endpoint of another asset than the price's has its rate, and USDT an amount at it, without which the
    /// payer can't pay to it.
    var hasEveryRate: Bool {
        endpoints.allSatisfy { endpoint in
            guard let asset = PaykitRequestPricing.asset(ofEndpoint: endpoint.identifier) else { return false }
            guard asset != price.asset else { return true }
            return asset == .usdt ? usdtUnits != nil : rates.contains { $0.asset == asset.rawValue }
        }
    }
}

/// The terms a request or subscription from this wallet is made with. Market rates are used only here; once made, the
/// request carries its own rates.
enum PaykitRequestPricing {
    static func subscriptionEndpoints(requested: PaykitAsset, available: [String], selected: [String]? = nil) -> [String] {
        available.filter {
            guard selected?.contains($0) ?? true else { return false }
            switch requested {
            case .btc: return PaykitBitcoin.isLightning($0) || PaykitBitcoin.isOnchain($0)
            case .usd: return $0 == PaykitUsdt.identifier
            case .usdt: return false
            }
        }
    }

    /// The whole sats a one-time request for `amount` asks for at the market rate.
    static func sats(for amount: PaykitAmount, market: PaykitExchangeRate?, at date: Date) throws -> UInt64 {
        try amount.converted(to: .btc, rate: market, at: date).atomic
    }

    /// The fixed rates of a one-time request for `amount` whose bitcoin endpoints expect exactly `sats`.
    static func rates(
        for amount: PaykitAmount,
        sats: UInt64,
        endpoints: [String],
        market: PaykitExchangeRate?,
        at date: Date
    ) throws -> [ConversionRate] {
        let rates = try rates(requested: amount.asset, endpoints: endpoints, market: market, at: date)
        guard amount.asset != .btc else { return rates }
        return try rates.map { rate in
            guard rate.asset == PaykitAsset.btc.rawValue else { return rate }
            return try ConversionRate(asset: rate.asset, value: bitcoinRate(for: amount, sats: sats))
        }
    }

    /// The bitcoin price of one unit of `amount`'s asset, rounded down. Both sides round the converted amount up, on
    /// Lightning to a millisat, so it comes back to whole `sats`; the market rate itself would leave a fraction, which no
    /// invoice of this wallet asks for.
    private static func bitcoinRate(for amount: PaykitAmount, sats: UInt64) throws -> String {
        guard sats > 0, amount.atomic > 0 else { throw PaykitAmountError.invalidAmount }
        let units = PaykitAmount.scale(amount.asset)
        var exact = Decimal(sats) * units / (Decimal(amount.atomic) * PaykitAmount.scale(.btc))
        var rate = Decimal()
        NSDecimalRound(&rate, &exact, 18, .down)
        // What rounding took off must stay below a millisat of the whole amount.
        let millisat = Decimal(sign: .plus, exponent: -11, significand: 1)
        guard rate > 0, (exact - rate) * Decimal(amount.atomic) / units < millisat else { throw PaykitAmountError.invalidAmount }
        return NSDecimalNumber(decimal: rate).stringValue
    }

    /// The asset an endpoint is paid in, nil for one this wallet doesn't offer.
    static func asset(ofEndpoint identifier: String) -> PaykitAsset? {
        if identifier == PaykitUsdt.identifier {
            return .usdt
        }
        return PaykitBitcoin.isLightning(identifier) || PaykitBitcoin.isOnchain(identifier) ? .btc : nil
    }

    static func rates(
        requested: PaykitAsset,
        endpoints: [String],
        market: PaykitExchangeRate?,
        at date: Date
    ) throws -> [ConversionRate] {
        let assets = Set(endpoints.compactMap(asset(ofEndpoint:)))
        return try assets.sorted { $0.rawValue < $1.rawValue }.filter { $0 != requested }.map { asset in
            var value = Decimal(1)
            if (requested == .btc) != (asset == .btc) {
                guard let market else { throw PaykitAmountError.rateUnavailable }
                let price = try market.value(at: date)
                value = requested == .btc ? price : Decimal(1) / price
                var rounded = Decimal()
                NSDecimalRound(&rounded, &value, 18, .bankers)
                value = rounded
            }
            guard !value.isNaN, value > 0 else { throw PaykitAmountError.rateUnavailable }
            return ConversionRate(asset: asset.rawValue, value: NSDecimalNumber(decimal: value).stringValue)
        }
    }
}
