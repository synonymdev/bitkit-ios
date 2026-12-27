import SwiftUI

struct FeeDisplayRow: View {
    let label: String
    /// Nil when it is not known, which shows as a dash and never as 0.
    let amount: UInt64?
    /// Shimmers the amount while it is being priced.
    var isLoading = false

    var showsDash: Bool {
        amount == nil && !isLoading
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CaptionMText(label)
                .padding(.bottom, 8)
            Group {
                if showsDash {
                    BodySSBText("—")
                } else {
                    MoneyText(sats: Int(amount ?? 0), size: .bodySSB, symbol: true, shimmer: isLoading)
                }
            }
            .padding(.bottom, 16)
            Divider()
        }
        .padding(.trailing, 8)
    }
}

#Preview {
    FeeDisplayRow(label: "Amount", amount: 50000)
        .preferredColorScheme(.dark)
}
