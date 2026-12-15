import Paykit
import SwiftUI

/// A Paykit amount: bitcoin as the user's money display, another asset as its value and code.
struct PaykitAmountText: View {
    let amount: Amount
    var size: MoneySize = .bodyMSB
    var prefix = ""
    var color: Color = .textPrimary

    var body: some View {
        if let sats = PaykitBitcoin.sats(amount) {
            MoneyText(sats: Int(clamping: sats), size: size, symbol: true,
                      prefix: prefix, color: color, symbolColor: .textSecondary, fillsWidth: false)
        } else {
            BodyMSBText(prefix + amount.value + " " + amount.asset.uppercased(), textColor: color)
        }
    }
}
