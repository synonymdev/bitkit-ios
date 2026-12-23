import SwiftUI

/// Tells that payments stand still, with the way to go on below when there is one.
struct PaymentsPausedCard<Action: View>: View {
    let title: String
    /// One paragraph each.
    let descriptions: [String]
    @ViewBuilder let action: Action

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BodyMSBText(title)
            ForEach(descriptions, id: \.self) { description in
                BodySText(description, textColor: .white64)
                    .padding(.top, 4)
            }
            action
                .padding(.top, 16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.gray6)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }
}

/// Shown while the Paykit wallet stands still because it was restored on another phone. Nothing takes it back but this button.
struct WalletPausedNotice: View {
    @EnvironmentObject private var app: AppViewModel

    @State private var isPaused = PaykitWalletPause.shared.stands
    @State private var isWorking = false

    var body: some View {
        // A stack is there without a card too, and hears of the change.
        VStack(spacing: 0) {
            if isPaused {
                PaymentsPausedCard(
                    title: t("subscriptions__phone_paused_title"), descriptions: [t("subscriptions__phone_paused_description")]
                ) {
                    CustomButton(title: t("subscriptions__phone_paused_use"), variant: .secondary, size: .small, isLoading: isWorking) {
                        await useThisPhone()
                    }
                    .accessibilityIdentifier("WalletPausedUseThisPhone")
                }
                .accessibilityIdentifier("WalletPaused")
                .padding(.top, 32)
            }
        }
        .onReceive(PaykitWalletPause.changedPublisher) { isPaused = PaykitWalletPause.shared.stands }
    }

    private func useThisPhone() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await PaykitWalletService.shared.useThisPhone()
        } catch {
            Logger.warn("The Paykit wallet isn't back on this phone: \(PaykitWalletService.describe(error))", context: "WalletPausedNotice")
            app.toast(type: .error, title: t("common__error"), description: t("other__try_again"))
        }
    }
}
