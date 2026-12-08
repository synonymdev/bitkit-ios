import SwiftUI

/// Connection indicator for a paired hardware wallet: the Bluetooth glyph, tinted green when
/// connected and gray when disconnected, or the scan glyph for a wallet added by QR code.
/// Mirrors bitkit-android's `HwWalletConnectionIcon`.
struct HwWalletConnectionIcon: View {
    let isConnected: Bool
    var isQr = false

    var body: some View {
        Image(isQr ? "scan" : "bluetooth-connected")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            // A QR wallet has no link to show; it is always ready to sign by QR codes.
            .foregroundColor(isConnected || isQr ? .greenAccent : .gray1)
            .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        if isQr {
            return t("hardware__connection_badge_qr")
        }
        return isConnected
            ? t("hardware__connection_badge_connected_bluetooth")
            : t("hardware__connection_badge_disconnected_bluetooth")
    }
}

#Preview {
    HStack(spacing: 24) {
        HwWalletConnectionIcon(isConnected: true).frame(width: 16, height: 16)
        HwWalletConnectionIcon(isConnected: false).frame(width: 16, height: 16)
    }
    .padding()
    .preferredColorScheme(.dark)
}
