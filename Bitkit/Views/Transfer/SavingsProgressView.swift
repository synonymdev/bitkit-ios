import SwiftUI

enum SavingsProgressState: Equatable {
    case inProgress
    case success
    case failed
    /// Spark's balance didn't move; `channelsMoved` when the channels still did.
    case sparkFailed(channelsMoved: Bool)

    init(_ outcome: SavingsTransferOutcome) {
        switch outcome {
        case .success: self = .success
        case .channelsInterrupted: self = .failed
        case let .sparkFailed(channelsMoved): self = .sparkFailed(channelsMoved: channelsMoved)
        }
    }
}

struct SavingsProgressContentView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel

    let progressState: SavingsProgressState

    @State private var outerRotation: Double = 0
    @State private var innerRotation: Double = 0
    @State private var transferRotation: Double = 0

    var navTitle: String {
        switch progressState {
        case .inProgress: return t("lightning__transfer__nav_title")
        case .failed: return t("lightning__savings_interrupted__nav_title")
        case .success: return t("lightning__transfer_success__nav_title")
        case .sparkFailed: return t("lightning__transfer__nav_title")
        }
    }

    var title: String {
        switch progressState {
        case .inProgress: return t("lightning__savings_progress__title")
        case .failed: return t("lightning__savings_interrupted__title")
        case .success: return t("lightning__transfer_success__title_savings")
        case .sparkFailed: return t("lightning__savings_spark_failed__title")
        }
    }

    var text: String {
        switch progressState {
        case .inProgress: return t("lightning__savings_progress__text")
        case .failed: return t("lightning__savings_interrupted__text")
        case .success: return t("lightning__transfer_success__text_savings")
        case let .sparkFailed(channelsMoved):
            return t(channelsMoved ? "lightning__savings_spark_failed__text_partial" : "lightning__savings_spark_failed__text")
        }
    }

    private var imageIdentifier: String? {
        switch progressState {
        case .success: "TransferSuccess"
        case .sparkFailed: "SavingsSparkFailed"
        default: nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationBar(title: navTitle, showBackButton: false)
                .padding(.bottom, 16)

            DisplayText(title, accentColor: .brandAccent)
                .padding(.bottom, 8)

            BodyMText(text, accentFont: Fonts.bold)

            Spacer()

            if progressState == .inProgress {
                ZStack(alignment: .center) {
                    // Outer ellipse
                    Image("ellipse-outer-brand")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 311, height: 311)
                        .rotationEffect(.degrees(outerRotation))

                    // Inner ellipse
                    Image("ellipse-inner-brand")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 207, height: 207)
                        .rotationEffect(.degrees(innerRotation))

                    // Transfer image
                    Image("transfer-figure")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 256, height: 256)
                        .rotationEffect(.degrees(transferRotation))
                }
                .frame(width: 320, height: 320)
                .clipped()
                .frame(maxWidth: .infinity)
                .onAppear {
                    withAnimation(.easeInOut(duration: 3).repeatForever(autoreverses: true)) {
                        outerRotation = -90
                    }

                    withAnimation(.easeInOut(duration: 3).repeatForever(autoreverses: true)) {
                        innerRotation = 120
                    }

                    withAnimation(.easeInOut(duration: 3).repeatForever(autoreverses: true)) {
                        transferRotation = 90
                    }
                }

            } else {
                Image(progressState == .success ? "check" : "exclamation-mark")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 256, height: 256)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifierIfPresent(imageIdentifier)
            }

            Spacer()

            if progressState != .inProgress {
                CustomButton(title: t(progressState == .success ? "common__continue" : "common__ok")) {
                    navigation.reset()
                }
                .accessibilityIdentifierIfPresent(imageIdentifier.map { "\($0)-button" })
            }
        }
        .navigationBarHidden(true)
        .allowSwipeBack(false)
        .padding(.horizontal, 16)
        .bottomSafeAreaPadding()
    }
}

struct SavingsProgressView: View {
    @EnvironmentObject var app: AppViewModel
    @EnvironmentObject var navigation: NavigationViewModel
    @EnvironmentObject var transfer: TransferViewModel
    @State private var progressState: SavingsProgressState = .inProgress

    var body: some View {
        SavingsProgressContentView(progressState: progressState)
            .onAppear {
                transfer.isSavingsProgressOpen = true
                // Disable screen timeout while the transfer runs
                UIApplication.shared.isIdleTimerDisabled = transfer.isSavingsTransferRunning
                if transfer.savingsProgress == nil, progressState == .inProgress {
                    // Another progress screen showed the result meanwhile.
                    navigation.reset()
                }
                showResult()
            }
            .onChange(of: transfer.savingsProgress) {
                showResult()
            }
            .onDisappear {
                transfer.isSavingsProgressOpen = false
                // Ensure we re-enable screen timeout when view disappears
                UIApplication.shared.isIdleTimerDisabled = false
            }
    }

    /// Shows the transfer's result once it ended, also when it ended while no progress screen was open.
    private func showResult() {
        guard transfer.isSavingsProgressOpen, let outcome = transfer.takeSavingsResult() else { return }
        UIApplication.shared.isIdleTimerDisabled = false
        if let message = transfer.sparkWithdrawError {
            app.toast(type: .error, title: t("lightning__savings_spark_failed__toast"), description: message)
        }
        withAnimation {
            progressState = SavingsProgressState(outcome)
        }
    }
}

#Preview("In Progress") {
    NavigationStack {
        SavingsProgressContentView(progressState: .inProgress)
            .environmentObject(AppViewModel())
            .environmentObject(TransferViewModel())
    }
    .preferredColorScheme(.dark)
}

#Preview("Success") {
    NavigationStack {
        SavingsProgressContentView(progressState: .success)
            .environmentObject(AppViewModel())
            .environmentObject(TransferViewModel())
    }
    .preferredColorScheme(.dark)
}

#Preview("Spark Failed") {
    NavigationStack {
        SavingsProgressContentView(progressState: .sparkFailed(channelsMoved: true))
            .environmentObject(AppViewModel())
            .environmentObject(TransferViewModel())
    }
    .preferredColorScheme(.dark)
}

#Preview("Failed") {
    NavigationStack {
        SavingsProgressContentView(progressState: .failed)
            .environmentObject(AppViewModel())
            .environmentObject(TransferViewModel())
    }
    .preferredColorScheme(.dark)
}
