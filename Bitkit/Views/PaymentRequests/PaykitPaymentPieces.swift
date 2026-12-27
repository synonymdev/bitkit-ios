import SwiftUI

/// The note on an activity whose Paykit payment needs a check. The caller's own container keeps `isShown` current with
/// `paykitPaymentCheck(activityId:needsCheck:)`, so a hidden note adds no gap to the caller's stack.
struct PaykitPaymentCheckNote: View {
    let isShown: Bool

    var body: some View {
        if isShown {
            HStack(alignment: .top, spacing: 8) {
                Image("warning")
                    .resizable()
                    .scaledToFit()
                    .foregroundColor(.yellowAccent)
                    .frame(width: 16, height: 16)
                CaptionText(t("wallet__payment_request_needs_check"), textColor: .white64)
            }
            .padding(.vertical, 16)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("PaykitPaymentCheckNote")
        }
    }
}

extension PaykitPaymentOption {
    /// The balance an endpoint is paid from: Lightning from spending, on-chain from savings, USDT from USDT; nil for one the
    /// wallet can't pay.
    init?(endpoint identifier: String) {
        if identifier == PaykitUsdt.identifier {
            self = .usdt
        } else if PaykitBitcoin.isLightning(identifier) {
            self = .spending
        } else if PaykitBitcoin.isOnchain(identifier) {
            self = .savings
        } else {
            return nil
        }
    }
}

extension View {
    /// Keeps `needsCheck` current for the activity: read off the main thread, and again whenever a payment's outcome
    /// changes the checks.
    func paykitPaymentCheck(activityId: String, needsCheck: Binding<Bool>) -> some View {
        modifier(PaykitPaymentCheckRefresh(activityId: activityId, needsCheck: needsCheck))
    }
}

private struct PaykitPaymentCheckRefresh: ViewModifier {
    /// Paykit's switch starts the check anew too.
    private struct Check: Equatable {
        let activityId: String
        let isOn: Bool
    }

    let activityId: String
    @Binding var needsCheck: Bool

    func body(content: Content) -> some View {
        content.task(id: Check(activityId: activityId, isOn: PaykitFeatureFlags.isUIEnabled)) {
            await refresh()
            for await _ in NotificationCenter.default.notifications(named: PaykitWalletRequests.changedNotification) {
                await refresh()
            }
        }
    }

    private func refresh() async {
        guard PaykitFeatureFlags.isUIEnabled else {
            needsCheck = false
            return
        }
        let activityId = activityId
        let hasCheck = await Task.detached { PaykitPaymentChecks.live.check(activityId: activityId) != nil }.value
        guard !Task.isCancelled else { return }
        needsCheck = hasCheck
    }
}
