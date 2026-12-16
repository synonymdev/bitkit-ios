import SwiftUI

/// Searching step of the Connect Hardware flow: the dashed-ring loading animation while scanning for
/// a nearby device, with an inline error message when a scan pass fails. A Jade in QR mode never
/// connects, so the step also offers adding one by its QR code.
struct HwSearchingView: View {
    let errorMessage: String?
    var onUseQrCode: () -> Void = {}
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("hardware__connect_title"))
                .padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 8) {
                DisplayText(t("hardware__connect_header"), accentColor: .blueAccent)

                BodyMText(
                    errorMessage ?? t("hardware__connect_text"),
                    textColor: errorMessage != nil ? .redAccent : .textSecondary
                )
                .frame(minHeight: 40, alignment: .top)
                .accessibilityIdentifier(
                    errorMessage != nil ? "HardwareWalletSearchingError" : "HardwareWalletSearchingText"
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)

            HwSearchingAnimation()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 16) {
                CustomButton(title: t("hardware__connect_qr"), variant: .secondary, shouldExpand: true) {
                    onUseQrCode()
                }
                .accessibilityIdentifier("HardwareWalletSearchingQr")

                CustomButton(title: t("common__cancel"), variant: .secondary, shouldExpand: true) {
                    onCancel()
                }
                .accessibilityIdentifier("HardwareWalletSearchingCancel")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HardwareWalletSearchingScreen")
    }
}

#Preview {
    HwSearchingView(errorMessage: nil, onCancel: {})
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .preferredColorScheme(.dark)
}

#Preview("Error") {
    HwSearchingView(errorMessage: t("hardware__search_error"), onCancel: {})
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .preferredColorScheme(.dark)
}
