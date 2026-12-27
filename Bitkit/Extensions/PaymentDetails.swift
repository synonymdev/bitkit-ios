import Foundation
import LDKNode

extension PaymentDetails {
    var amountSats: UInt64? {
        if let amountMsat {
            return LightningAmountConversion.satsCeil(fromMsats: amountMsat)
        }

        return nil
    }

    var statusDebugEmoji: String {
        switch status {
        case .failed:
            return "❌"
        case .pending:
            return "⏳"
        case .succeeded:
            return "✅"
        }
    }
}
