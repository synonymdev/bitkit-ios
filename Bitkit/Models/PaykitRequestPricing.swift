import Foundation
import Paykit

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

    static func rates(
        requested: PaykitAsset,
        endpoints: [String],
        market: PaykitExchangeRate?,
        at date: Date
    ) throws -> [ConversionRate] {
        let assets = Set(endpoints.compactMap { endpoint -> PaykitAsset? in
            if endpoint == PaykitUsdt.identifier {
                return .usdt
            }
            return PaykitBitcoin.isLightning(endpoint) || PaykitBitcoin.isOnchain(endpoint) ? .btc : nil
        })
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
