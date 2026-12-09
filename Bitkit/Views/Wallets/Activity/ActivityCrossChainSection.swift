import SwiftUI

/// The USDT delivery of a Spending payment to a USDT address: recipient, network, what the recipient got, the delivery
/// transaction and the order's status.
struct ActivityCrossChainSection: View {
    let record: SparkCrossChainRecord
    let accentColor: Color

    @EnvironmentObject private var app: AppViewModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                truncatedCell(title: t("usdt__to_address"), value: record.recipient, icon: "user")
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ActivityCrossChainRecipient")
                UsdtDetailCell(title: t("usdt__recipient_network"), value: record.destination?.label ?? record.chain, icon: "usdt-network",
                               iconColor: accentColor)
            }
            HStack(alignment: .top, spacing: 16) {
                // A failed or refunded order delivered nothing, so it shows no amount.
                if let received = record.receivedUsdt, record.status != .failed, record.status != .refunded {
                    UsdtDetailCell(title: t("usdt__recipient_gets"), value: (received.isEstimate ? "±" : "") + usdtExactAmount(received.amount),
                                   icon: "arrow-down-right", iconColor: accentColor)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("ActivityCrossChainReceived")
                }
                UsdtDetailCell(title: t("usdt__provider_status"), value: statusLabel, icon: "hourglass-simple", iconColor: accentColor)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ActivityCrossChainStatus")
            }
            if let txHash = record.txHash {
                // Opens the explorer where the app knows one for the network; elsewhere copies the hash.
                Button {
                    if let url = record.explorerURL {
                        openURL(url)
                    } else {
                        UIPasteboard.general.string = txHash
                        app.toast(type: .success, title: t("common__copied"), description: txHash)
                    }
                } label: {
                    truncatedCell(title: t("usdt__destination_tx"), value: txHash, icon: "branch")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ActivityCrossChainTx")
            }
        }
    }

    private var statusLabel: String {
        switch record.status {
        case .pending: t("usdt__delivering")
        case .completed: t("usdt__confirmed")
        case .failed: t("usdt__failed")
        case .refundNeeded: t("usdt__deposit_needs_attention")
        case .refunded: t("usdt__deposit_refunded")
        }
    }

    private func truncatedCell(title: String, value: String, icon: String) -> some View {
        SendSectionView(title, dividerSpacing: 15, labelKerning: 1, labelLineHeight: 18) {
            HStack(spacing: 4) {
                Image(icon).resizable().scaledToFit().frame(width: 16, height: 16).foregroundColor(accentColor)
                BodySSBText(value, kerning: 0.4, lineHeight: 20).lineLimit(1).truncationMode(.middle)
            }
            .frame(minHeight: 20, alignment: .leading)
        }
    }
}
