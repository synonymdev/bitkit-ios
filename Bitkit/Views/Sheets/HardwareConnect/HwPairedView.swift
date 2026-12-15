import SwiftUI

/// Paired step, shared by the standard wallet and by a passphrase wallet found afterwards: both
/// confirm the watched balance and its Bitkit-side label over the coin illustration, and both can add
/// another passphrase wallet from the same device before finishing. A Jade holds one wallet per
/// device, so its step offers Finish alone.
struct HwPairedView: View {
    let deviceName: String
    let balanceSats: UInt64
    var isBalanceLoaded = true
    @Binding var labelText: String
    let onPassphrase: () -> Void
    let onFinish: () -> Void
    var vendor: HwWalletVendor = .trezor
    /// Set for the step confirming a passphrase wallet, which says so in its own words.
    var isPassphraseWallet = false

    /// Coins illustration width as a fraction of the sheet — the 256-wide Visual in the 375-wide Figma frame.
    private let coinsWidthRatio: CGFloat = 256.0 / 375.0

    private var header: String {
        isPassphraseWallet ? t(Self.passphraseHeaderKey(balanceSats: balanceSats)) : vendor.pairedHeader
    }

    /// "Funds found" only when there are funds: an empty passphrase wallet is just paired.
    static func passphraseHeaderKey(balanceSats: UInt64) -> String {
        balanceSats == 0 ? "hardware__passphrase_paired_header_empty" : "hardware__passphrase_paired_header"
    }

    private var text: String {
        t(Self.textKey(isPassphraseWallet: isPassphraseWallet, balanceSats: balanceSats, isBalanceLoaded: isBalanceLoaded))
    }

    /// The found-funds copy only when there are funds, and the no-funds copy only once the balance is known: until
    /// every account's watcher has reported, a 0 balance may still be partial, so it gets copy that it is being checked.
    static func textKey(isPassphraseWallet: Bool, balanceSats: UInt64, isBalanceLoaded: Bool = true) -> String {
        let key = isPassphraseWallet ? "hardware__passphrase_paired_text" : "hardware__paired_text"
        if balanceSats > 0 {
            return key
        }
        return isBalanceLoaded ? "\(key)_empty" : "\(key)_loading"
    }

    private var screenIdentifier: String {
        isPassphraseWallet ? "HardwareWalletPassphrasePairedScreen" : "HardwareWalletPairedScreen"
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { geo in
                Image("coin-stack-3")
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width * coinsWidthRatio)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                SheetHeader(title: t("hardware__paired_title"))
                    .padding(.horizontal, 16)

                VStack(alignment: .leading, spacing: 0) {
                    DisplayText(header, accentColor: .blueAccent)

                    BodyMText(text)
                        .padding(.top, 8)

                    HwPairedBalanceView(name: deviceName, sats: balanceSats)
                        .padding(.top, 32)

                    CaptionMText(t("hardware__paired_label"))
                        .padding(.top, 32)
                        .padding(.bottom, 8)

                    TextField(
                        deviceName,
                        text: $labelText,
                        testIdentifier: "HardwareWalletLabelInput"
                    )
                }
                .padding(.horizontal, 16)

                Spacer(minLength: 0)

                HStack(spacing: 16) {
                    if vendor.supportsPassphraseWallets {
                        CustomButton(title: t("hardware__passphrase_button"), variant: .secondary, shouldExpand: true) {
                            onPassphrase()
                        }
                        .accessibilityIdentifier("HardwareWalletPairedPassphrase")
                    }

                    CustomButton(title: t("hardware__paired_finish"), shouldExpand: true) {
                        onFinish()
                    }
                    .accessibilityIdentifier("HardwareWalletPairedFinish")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(screenIdentifier)
    }
}

/// Device name over its watch-only balance, styled like the app's wallet balance rows.
private struct HwPairedBalanceView: View {
    let name: String
    let sats: UInt64

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CaptionMText(name)

            HStack(spacing: 8) {
                Image("btc-circle-blue")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)

                MoneyText(sats: Int(clamping: sats), size: .subtitle, symbol: true, symbolColor: .textPrimary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview("Paired") {
    HwPairedView(
        deviceName: "Trezor Safe 3",
        balanceSats: 10_562_411,
        labelText: .constant("Trezor Safe 3"),
        onPassphrase: {},
        onFinish: {}
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.black)
    .environmentObject(CurrencyViewModel())
    .preferredColorScheme(.dark)
}

#Preview("Jade") {
    HwPairedView(
        deviceName: "Jade",
        balanceSats: 10_562_411,
        labelText: .constant("Jade"),
        onPassphrase: {},
        onFinish: {},
        vendor: .blockstream
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.black)
    .environmentObject(CurrencyViewModel())
    .preferredColorScheme(.dark)
}

#Preview("Passphrase funds found") {
    HwPairedView(
        deviceName: "Trezor Safe 3",
        balanceSats: 5_214_983,
        labelText: .constant("Trezor Safe 3"),
        onPassphrase: {},
        onFinish: {},
        isPassphraseWallet: true
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.black)
    .environmentObject(CurrencyViewModel())
    .preferredColorScheme(.dark)
}
