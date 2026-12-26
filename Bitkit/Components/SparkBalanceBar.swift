import SwiftUI

/// Spark's spending balance, and receiving with no limit while Spark can receive.
struct SparkBalanceBar: View {
    let balanceSats: UInt64
    let isReceiving: Bool

    private var spendingTrackColor: Color {
        balanceSats == 0 ? .gray6 : .purple50
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                HStack(spacing: 4) {
                    Image("arrow-up")
                        .resizable()
                        .frame(width: 14, height: 14)
                        .foregroundColor(.purpleAccent)

                    BodySSBText(formattedBalance, textColor: .purpleAccent)
                }

                Spacer()

                if isReceiving {
                    HStack(spacing: 4) {
                        Image("arrow-down")
                            .resizable()
                            .frame(width: 14, height: 14)
                            .foregroundColor(.white)

                        CaptionBText(t("lightning__spark_receiving_unlimited"), textColor: .white)
                    }
                }
            }

            Group {
                if isReceiving {
                    HStack(spacing: 4) {
                        ZStack(alignment: .trailing) {
                            Rectangle()
                                .fill(spendingTrackColor)
                                .cornerRadius(8, corners: [.topLeft, .bottomLeft])

                            Rectangle()
                                .fill(Color.purpleAccent)
                                .frame(width: balanceSats == 0 ? 0 : 100)
                                .cornerRadius(8, corners: [.topLeft, .bottomLeft])
                        }

                        Rectangle()
                            .fill(Color.white)
                            .cornerRadius(8, corners: [.topRight, .bottomRight])
                    }
                } else {
                    Rectangle()
                        .fill(balanceSats == 0 ? spendingTrackColor : .purpleAccent)
                        .cornerRadius(8)
                }
            }
            .frame(height: 16)
        }
    }

    private var formattedBalance: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = " "
        formatter.groupingSize = 3
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: balanceSats)) ?? String(balanceSats)
    }
}

private extension View {
    func cornerRadius(_ radius: CGFloat, corners: UIRectCorner) -> some View {
        clipShape(RoundedCornerShape(radius: radius, corners: corners))
    }
}

private struct RoundedCornerShape: Shape {
    var radius: CGFloat
    var corners: UIRectCorner

    func path(in rect: CGRect) -> Path {
        let path = UIBezierPath(
            roundedRect: rect,
            byRoundingCorners: corners,
            cornerRadii: CGSize(width: radius, height: radius)
        )
        return Path(path.cgPath)
    }
}

#Preview {
    VStack(spacing: 32) {
        SparkBalanceBar(balanceSats: 580_000, isReceiving: true)
        SparkBalanceBar(balanceSats: 580_000, isReceiving: false)
        SparkBalanceBar(balanceSats: 0, isReceiving: true)
        SparkBalanceBar(balanceSats: 0, isReceiving: false)
    }
    .padding(16)
    .preferredColorScheme(.dark)
}
