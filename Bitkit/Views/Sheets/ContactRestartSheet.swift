import Paykit
import SwiftUI

struct ContactRestartSheetItem: SheetItem {
    let id: SheetID = .contactRestart
    let size: SheetSize = .large
}

/// Starts contact payments again after their server lost the account. Closes by itself once they work again.
struct ContactRestartSheet: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    let config: ContactRestartSheetItem

    @State private var loss = PaykitAccountLoss.shared.offered

    var body: some View {
        Sheet(id: .contactRestart, data: config) {
            ContactRestartContent(
                loss: loss, onLater: { sheets.hideSheet() }, onRestart: { Task { await restart() } }, onOpenRing: { Task { await openRing() } }
            )
        }
        .onReceive(PaykitAccountLoss.changedPublisher) { loss = PaykitAccountLoss.shared.offered }
        .onAppear {
            // They can work again since the sheet was asked for.
            if PaykitAccountLoss.shared.offered == .none {
                sheets.hideSheetIfActive(.contactRestart, reason: "Contact payments work again")
            }
        }
    }

    /// Goes on when the sheet closes.
    private func restart() async {
        do {
            guard try await PaykitWalletService.startAccountAgain() else { return }
            app.toast(type: .success, title: t("other__contact_restart__success"))
            await PaykitAuthorizedApps().accountStartedAgain()
        } catch {
            // The sheet says by now where it can be done.
            guard !PaykitWalletService.isManagedElsewhere(error) else { return }
            var description = t("other__try_again")
            if case WalletError.UpdateRequired = error {
                description = t("profile__update_required")
            }
            app.toast(type: .error, title: t("common__error"), description: description)
        }
    }

    private func openRing() async {
        guard let url = PaykitRingLink.app, await UIApplication.shared.open(url) else {
            app.toast(type: .error, title: t("common__error"), description: t("other__try_again"))
            return
        }
    }
}

struct ContactRestartContent: View {
    let loss: PaykitAccountLoss.State
    let onLater: () -> Void
    let onRestart: () -> Void
    let onOpenRing: () -> Void

    private var isInRing: Bool {
        if case .inRing = loss {
            return true
        }
        return false
    }

    var body: some View {
        SheetIntro(
            navTitle: t("other__contact_restart__nav_title"),
            title: t("other__contact_restart__title"),
            description: isInRing ? t("other__contact_restart__text_ring") : t("other__contact_restart__text"),
            image: "exclamation-mark",
            continueText: isInRing ? t("other__contact_restart__open_ring") : t("other__contact_restart__continue"),
            cancelText: t("common__later"),
            accentColor: .yellowAccent,
            testID: "ContactRestartSheet",
            isContinuing: loss.isRunning,
            onCancel: onLater,
            onContinue: isInRing ? onOpenRing : onRestart
        )
    }
}

/// Opens the sheet for as long as contact payments stand still.
struct ContactRestartSettingsRow: View {
    @EnvironmentObject private var sheets: SheetViewModel

    @State private var loss = PaykitAccountLoss.shared.offered

    var body: some View {
        // A stack is there without a row too, and hears of the change.
        VStack(spacing: 0) {
            if loss != .none {
                Button {
                    sheets.showSheet(.contactRestart)
                } label: {
                    SettingsRow(title: t("other__contact_restart__nav_title"), iconName: "arrows-clockwise")
                }
                .accessibilityIdentifier("ContactRestartSettings")
            }
        }
        .onReceive(PaykitAccountLoss.changedPublisher) { loss = PaykitAccountLoss.shared.offered }
    }
}
