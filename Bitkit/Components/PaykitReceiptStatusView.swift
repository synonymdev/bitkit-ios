import SwiftUI

/// The Paykit receipt line of a received payment.
struct PaykitReceiptStatusView: View {
    let status: PaykitSentReceipt.State

    private var text: String {
        switch status {
        case .sending: t("wallet__receipt_sending")
        case .sent: t("wallet__receipt_sent")
        case .failed: t("wallet__receipt_failed")
        case .unknown: ""
        }
    }

    var body: some View {
        CaptionBText(text, textColor: status == .failed ? .redAccent : .white64)
            .accessibilityIdentifier("PaykitReceiptStatus")
    }
}

/// Shows the receipt line for a received payment, keyed by its hash, transaction ID or USDT transfer ID, once
/// there is one.
struct PaykitReceiptStatusLine: View {
    let payment: String

    var body: some View {
        if let status = PaykitReceipts.shared.state(payment) {
            PaykitReceiptStatusView(status: status)
        }
    }
}

#Preview {
    VStack(alignment: .leading, spacing: 8) {
        PaykitReceiptStatusView(status: .sending)
        PaykitReceiptStatusView(status: .sent)
        PaykitReceiptStatusView(status: .failed)
    }
    .padding()
    .background(Color.black)
}
