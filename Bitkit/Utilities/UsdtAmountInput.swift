import BitkitCore
import Foundation

/// Reads a USDT amount typed on the number pad, which may use the locale's decimal separator.
enum UsdtAmountInput {
    /// The typed amount in atomic USDT units, or nil unless it is a valid amount above zero.
    static func atomic(_ value: String, decimalSeparator: String = Locale.current.decimalSeparator ?? ".") -> UInt64? {
        guard let atomic = try? parse(value, decimalSeparator: decimalSeparator), atomic > 0 else { return nil }
        return atomic
    }

    /// The typed amount in atomic USDT units, throwing bitkit-core's error when it is not a valid amount.
    static func parse(_ value: String, decimalSeparator: String = Locale.current.decimalSeparator ?? ".") throws -> UInt64 {
        try usdtParseAmount(value: value.replacingOccurrences(of: decimalSeparator, with: "."))
    }

    /// The typed amount in canonical form, as `1.5` for `01.50`, or nil unless it is a valid amount above zero.
    static func normalized(_ value: String, decimalSeparator: String = Locale.current.decimalSeparator ?? ".") -> String? {
        atomic(value, decimalSeparator: decimalSeparator).map { usdtFormatAmount(amount: $0) }
    }
}
