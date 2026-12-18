import Paykit
import SwiftUI

/// A Paykit amount: bitcoin as the user's money display, another asset as its value and code, at the same size.
struct PaykitAmountText: View {
    let amount: Amount
    var size: MoneySize = .bodyMSB
    var prefix = ""
    var color: Color = .textPrimary

    var body: some View {
        // A fraction of a sat shows as the whole sats it rounds up to, as the wallet pays whole sats.
        if let sats = PaykitBitcoin.sats(amount) ?? PaykitBitcoin.satsRoundedUp(amount) {
            MoneyText(sats: Int(clamping: sats), size: size, symbol: true,
                      prefix: prefix, color: color, symbolColor: .textSecondary, fillsWidth: false)
        } else {
            sized(prefix + Self.assetText(amount))
        }
    }

    /// A plain decimal value in the user's locale with every fraction digit kept but trailing zeros, then the asset's code;
    /// any other value, or one with more digits than a `Decimal` holds exactly, is shown as sent.
    static func assetText(_ amount: Amount, locale: Locale = .current) -> String {
        let code = amount.asset.uppercased()
        let parts = amount.value.split(separator: ".", omittingEmptySubsequences: false)
        let isDigits = { (part: Substring) in !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber } }
        guard (1 ... 2).contains(parts.count), parts.allSatisfy(isDigits), parts.joined().count <= 38,
              let value = Decimal(string: amount.value, locale: Locale(identifier: "en_US_POSIX"))
        else {
            return amount.value + " " + code
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = locale
        formatter.maximumFractionDigits = parts.count == 2 ? parts[1].count : 0
        return (formatter.string(from: value as NSDecimalNumber) ?? amount.value) + " " + code
    }

    @ViewBuilder
    private func sized(_ text: String) -> some View {
        switch size {
        case .display: DisplayText(text, textColor: color)
        case .title: TitleText(text, textColor: color)
        case .subtitle: SubtitleText(text, textColor: color)
        case .bodyMSB: BodyMSBText(text, textColor: color)
        case .bodySSB: BodySSBText(text, textColor: color)
        case .caption: CaptionMText(text, textColor: color)
        case .captionB: CaptionBText(text, textColor: color)
        }
    }
}
