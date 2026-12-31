import SwiftUI

/// Why nothing can leave savings now, for as long as that is so. Nothing while something can.
struct SavingsNotReadyNote: View {
    var isShort = false

    @ObservedObject private var onchain = OnchainReadinessSource.shared

    var body: some View {
        if let refusal = isShort ? onchain.current.shortRefusal : onchain.current.shownRefusal {
            HStack(alignment: .center, spacing: 16) {
                BodySText(refusal, textColor: .textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("SavingsNotReady")
                if onchain.current.unavailableText != nil || onchain.current.hasFailedToCatchUp {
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

/// The note in the room that is left: whole, or its first paragraph, or nothing. It never pushes what stands around it.
struct FittingSavingsNotReadyNote: View {
    var body: some View {
        ViewThatFits(in: .vertical) {
            SavingsNotReadyNote()
                .padding(.bottom, 16)
            SavingsNotReadyNote(isShort: true)
                .padding(.bottom, 16)
            Color.clear
                .frame(height: 0)
        }
    }
}
