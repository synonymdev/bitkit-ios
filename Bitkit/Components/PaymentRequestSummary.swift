import SwiftUI

struct PaymentRequestSummary: View {
    let contactName: String
    let note: String?
    let accentColor: Color
    var showsFullNote = false

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            SendSectionView(t("wallet__send_from")) {
                paymentRequestSummaryValue(
                    contactName,
                    icon: "user",
                    accessibilityIdentifier: "PaymentRequestFrom"
                )
            }

            SendSectionView(t("wallet__payment_request_for")) {
                paymentRequestSummaryValue(
                    note ?? t("wallet__payment_request_for_not_specified"),
                    icon: "note",
                    textColor: note == nil ? .textSecondary : .textPrimary,
                    accessibilityIdentifier: "PaymentRequestFor",
                    wraps: showsFullNote && note != nil
                )
            }
        }
    }

    private func paymentRequestSummaryValue(
        _ text: String,
        icon: String,
        textColor: Color = .textPrimary,
        accessibilityIdentifier: String,
        wraps: Bool = false
    ) -> some View {
        HStack(alignment: wraps ? .top : .center, spacing: 4) {
            Image(icon)
                .resizable()
                .scaledToFit()
                .foregroundColor(accentColor)
                .frame(width: 16, height: 16)

            let value = BodySSBText(text, textColor: textColor)
                .lineLimit(wraps ? nil : 1)
                .accessibilityIdentifier(accessibilityIdentifier)
            if wraps {
                ViewThatFits(in: .vertical) {
                    value.fixedSize(horizontal: false, vertical: true)
                    ScrollView { value.fixedSize(horizontal: false, vertical: true) }
                }
                .frame(maxHeight: 100)
            } else {
                value
            }
        }
    }
}
