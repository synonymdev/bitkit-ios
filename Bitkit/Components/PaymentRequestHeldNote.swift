import SwiftUI

/// Says on the review of a request from before this wallet's backup was restored that it may no longer be wanted.
struct PaymentRequestHeldNote: View {
    let request: PaykitIncomingRequest?

    var body: some View {
        if request?.held != nil {
            BodyMText(t("wallet__payment_request_held_after_restore"), textColor: .white64)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 16)
                .accessibilityIdentifier("PaymentRequestHeldAfterRestore")
        }
    }
}
