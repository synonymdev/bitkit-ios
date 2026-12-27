import SwiftUI

/// Why nothing can leave savings now, for as long as that is so. Nothing while something can.
struct SavingsNotReadyNote: View {
    @ObservedObject private var onchain = OnchainReadinessSource.shared

    var body: some View {
        if let refusal = onchain.current.shownRefusal {
            HStack(alignment: .center, spacing: 16) {
                BodySText(refusal, textColor: .textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("SavingsNotReady")
                if onchain.current.unavailableText != nil {
                    CustomButton(title: t("common__retry"), size: .small) {
                        await onchain.requests.retry()
                    }
                    .fixedSize()
                    .accessibilityIdentifier("SavingsNotReadyRetry")
                }
            }
            .keepsScreenAwake(onchain.current.keepsScreenAwake)
        }
    }
}
