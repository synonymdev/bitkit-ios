import SwiftUI

/// Says on the review of a request from before this wallet's backup was restored, or from before the server lost the account,
/// what may have happened to it since.
struct PaymentRequestHeldNote: View {
    @EnvironmentObject private var app: AppViewModel

    let request: PaykitIncomingRequest?

    var body: some View {
        ForEach(request?.warningKeys(payingAt: app.contactPaymentContext?.destinations ?? []) ?? [], id: \.self) { key in
            BodyMText(t(key), textColor: .white64)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 16)
                .accessibilityIdentifier(
                    key == "wallet__payment_request_held_after_restore" ? "PaymentRequestHeldAfterRestore" : "PaymentRequestBeforeLoss"
                )
        }
    }
}
