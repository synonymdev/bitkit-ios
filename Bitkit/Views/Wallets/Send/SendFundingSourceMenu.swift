import SwiftUI

/// A wallet a payment can be paid from, as the funding-source picker lists it.
struct SendFundingSourceOption {
    enum Balance {
        case sats(UInt64)
        case usdt(UInt64?)
    }

    let source: SendFundingSource
    let label: String
    let icon: String
    let color: Color
    let balance: Balance
    let isEnabled: Bool
    /// A hardware wallet's connection, shown next to its name.
    var isConnected: Bool?
    /// Whether that hardware wallet signs by QR code, which its connection icon shows.
    var isQr = false
}

/// The funding-source picker: every wallet with its balance, the selected one checked and the ones that can't pay dimmed.
struct SendFundingSourceMenu: View {
    let options: [SendFundingSourceOption]
    let selected: SendFundingSource
    var isDisabled = false
    let onSelect: (SendFundingSource) -> Void

    @EnvironmentObject private var settings: SettingsViewModel

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows

            ScrollView {
                rows
            }
        }
        .frame(width: 250)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("SendFundingSources")
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                Button {
                    onSelect(option.source)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            CaptionMText(option.label, kerning: 1, lineHeight: 18).lineLimit(1)
                            if let isConnected = option.isConnected {
                                HwWalletConnectionIcon(isConnected: isConnected, isQr: option.isQr)
                                    .frame(width: 16, height: 16)
                            }
                        }
                        HStack(spacing: 8) {
                            Image(option.icon).resizable().scaledToFit().frame(width: 24, height: 24)
                            switch option.balance {
                            case let .usdt(balance):
                                BodyMSBText(settings.hideBalance ? "•••••" : balance.map { usdtOverviewAmount($0) } ?? "—",
                                            kerning: 0, lineHeight: 22)
                            case let .sats(sats):
                                MoneyText(sats: Int(clamping: sats), forceUnit: .bitcoin, size: .bodyMSB,
                                          symbol: false, enableHide: true, fillsWidth: false, kerning: 0, lineHeight: 22)
                            }
                            Spacer(minLength: 0)
                            if option.source == selected {
                                Image("check-mark").resizable().scaledToFit().frame(width: 16, height: 16)
                                    .foregroundStyle(option.color)
                            }
                        }
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NoAnimationButtonStyle())
                .disabled(!option.isEnabled || isDisabled)
                .opacity(option.isEnabled ? 1 : 0.30)
                .accessibilityIdentifier("SendFundingSource-\(index)")
                if index < options.count - 1 {
                    CustomDivider()
                }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
    }
}
