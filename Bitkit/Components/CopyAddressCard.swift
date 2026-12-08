import SwiftUI

struct CopyAddressPair {
    enum AddressType {
        case onchain
        case lightning
    }

    let title: String
    let address: String
    let type: AddressType
    var shareText: String?
}

struct CopyAddressCard: View {
    let addresses: [CopyAddressPair]
    @Binding var navigationPath: [ReceiveRoute]
    var editRoute: ReceiveRoute?
    var accentColor: Color?
    var copyMessage: String?
    var onShare: (() -> Void)?
    @State private var showTooltipForIndex: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            ForEach(0 ..< addresses.count, id: \.self) { index in
                let pair = addresses[index]

                ZStack(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        CaptionMText(pair.title)
                            .padding(.bottom, 12)

                        BodySText(pair.address, textColor: .textPrimary, contextualAlternates: false)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .padding(.bottom, 12)
                            .accessibilityIdentifier(pair.type == .onchain ? "ReceiveOnchainAddress" : "ReceiveLightningAddress")

                        HStack(spacing: 8) {
                            if let editRoute {
                                CustomButton(
                                    title: t("common__edit"),
                                    size: .small,
                                    icon: Image("pencil").foregroundColor(buttonAccentColor(for: pair)),
                                    shouldExpand: true
                                ) {
                                    navigationPath.append(editRoute)
                                }
                            }

                            CustomButton(
                                title: t("common__copy"),
                                size: .small,
                                icon: Image("copy").foregroundColor(buttonAccentColor(for: pair)),
                                shouldExpand: true
                            ) {
                                onCopy(address: pair.address, index: index)
                            }

                            if let onShare {
                                CustomButton(
                                    title: t("common__share"),
                                    size: .small,
                                    icon: Image("share").foregroundColor(buttonAccentColor(for: pair)),
                                    shouldExpand: true,
                                    action: onShare
                                )
                            } else {
                                ShareLink(
                                    item: pair.shareText ?? pair.address,
                                    preview: SharePreview(pair.address, image: Image("app-icon-orange"))
                                ) {
                                    CustomButton(
                                        title: t("common__share"),
                                        size: .small,
                                        icon: Image("share").foregroundColor(buttonAccentColor(for: pair)),
                                        shouldExpand: true
                                    )
                                }
                            }
                        }
                    }

                    // Absolutely positioned tooltip below the address text
                    if showTooltipForIndex == index {
                        VStack {
                            Spacer()
                                .frame(height: 60) // Position below address text

                            Tooltip(text: copyMessage ?? t("wallet__receive_copied"))
                                .multilineTextAlignment(.center)
                                .transition(.opacity.combined(with: .scale(scale: 0.8)))
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 32)
        .padding(.horizontal, UIScreen.main.isSmall ? 16 : 32)
        .background(Color.black)
        .cornerRadius(8)
        .aspectRatio(1, contentMode: .fit)
    }

    private func buttonAccentColor(for pair: CopyAddressPair) -> Color {
        accentColor ?? (pair.type == .lightning ? .purpleAccent : .brandAccent)
    }

    private func onCopy(address: String, index: Int) {
        UIPasteboard.general.string = address
        Haptics.play(.copiedToClipboard)

        // Show tooltip for this specific address
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            showTooltipForIndex = index
        }

        // Hide tooltip after delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                showTooltipForIndex = nil
            }
        }
    }
}
