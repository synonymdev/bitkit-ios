import Paykit
import SwiftUI

/// Asks what a restored Paykit wallet needs, one question at a time (`PaykitWalletRestore.question`).
struct PaykitRestoreAlert: ViewModifier {
    @EnvironmentObject private var app: AppViewModel
    @State private var restore = PaykitWalletRestore.shared
    /// Something UIKit would drop an alert over is on screen, such as a sheet; the question waits until it is gone.
    var isHeld = false
    /// The question on screen. Each one is presented anew once the last alert left, so one that follows another straight
    /// away still shows, and none shows while an answer runs.
    @State private var shown: PaykitWalletRestore.Question?

    func body(content: Content) -> some View {
        content
            .alert(title(shown), isPresented: isShown, presenting: shown) { asked in
                buttons(asked)
            } message: { asked in
                Text(message(asked))
            }
            .onAppear {
                restore.clearDismissals()
                present()
            }
            .onChange(of: restore.question) { present() }
            // A contacts list opened while an answer ran shows the next question once it ends.
            .onChange(of: restore.isAnswering) { present() }
            // Once whatever covered the screen went, after its slide-out; a change before then cancels the wait.
            .task(id: isHeld) {
                if !isHeld {
                    try? await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds))
                    guard !Task.isCancelled else { return }
                }
                present()
            }
    }

    private var isShown: Binding<Bool> {
        Binding(get: { shown != nil }, set: { isShown in
            if !isShown {
                dismissed()
            }
        })
    }

    private func present() {
        // A sign-out or wipe took the question away, or something covered the screen, which UIKit drops an alert under:
        // it is shown again once the screen is uncovered.
        if restore.question == nil || isHeld {
            shown = nil
        }
        guard shown == nil, !restore.isAnswering, !isHeld else { return }
        shown = restore.question
    }

    private func dismissed() {
        shown = nil
        // The next alert waits until this one has slid out, as UIKit drops one raised while the last one leaves.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds))
            present()
        }
    }

    @ViewBuilder
    private func buttons(_ question: PaykitWalletRestore.Question) -> some View {
        switch question {
        case .device:
            Button(t("paykit__restore_device_in_possession")) { answer(.inPossession) }
            Button(t("paykit__restore_device_wiped")) { answer(.knownWiped) }
            Button(t("paykit__restore_device_unaccounted")) { answer(.unaccountedFor) }
            Button(t("common__later"), role: .cancel) { restore.dismissDevice() }
        case .namingKey:
            Button(t("paykit__restore_naming_key_confirm")) { answer(.unaccountedFor) }
            Button(t("common__later"), role: .cancel) { restore.dismissNamingKey() }
        case let .registrations(shown):
            Button(t("common__yes")) {
                act(question) { try await $0.confirmRegistrations(shown, wallet: $1, handle: PaykitWalletService.handleResolved($1)) }
            }
            Button(t("common__no")) {
                act(question) { try await $0.refuseRegistrations(shown, wallet: $1, handle: PaykitWalletService.handleResolved($1)) }
            }
        case .reconciled:
            Button(t("common__ok")) { act(question) { try await $0.endReconciliation(wallet: $1) } }
        case let .held(list):
            Button(t("paykit__held_list_confirm")) { act(question) { try await $0.confirmHeldList(list, wallet: $1) } }
            Button(t("common__later"), role: .cancel) { restore.dismissHeldList(list) }
        case .ownRecordConflict:
            Button(t("common__ok")) { restore.dismissOwnRecordConflict() }
        }
    }

    private func title(_ question: PaykitWalletRestore.Question?) -> String {
        switch question {
        case .device, nil: t("paykit__restore_device_title")
        case .namingKey: t("paykit__restore_naming_key_title")
        case .registrations: t("paykit__restore_registrations_title")
        case .reconciled: t("paykit__reconcile_title")
        case .held: t("paykit__held_list_title")
        case .ownRecordConflict: t("paykit__own_record_conflict_title")
        }
    }

    private func message(_ question: PaykitWalletRestore.Question) -> String {
        switch question {
        case .device: t("paykit__restore_device_text")
        case .namingKey: t("paykit__restore_naming_key_text")
        case .registrations: t("paykit__restore_registrations_text")
        case let .reconciled(hasDoubtful, isPayerSkipped):
            [
                t("paykit__reconcile_text"),
                hasDoubtful ? t("paykit__reconcile_doubtful") : nil,
                isPayerSkipped ? t("paykit__reconcile_payer_skipped") : nil,
            ].compactMap { $0 }.joined(separator: "\n\n")
        case .held: t("paykit__held_list_text")
        case .ownRecordConflict: t("paykit__own_record_conflict_text")
        }
    }

    /// Runs on its own, so leaving the screen doesn't cancel it; the list reloads when the wallet opens.
    private func answer(_ device: BackupDevice) {
        guard restore.beginAnswering() else { return }
        let started = restore.generation
        Task { @MainActor in
            let opened = await Task.detached { await PaykitWalletService.shared.answerRestoreDevice(device, generation: started) }.value
            // An open that failed, as offline, asks again on the next visit, not over the error at once.
            if !opened, restore.generation == started, let question = restore.question {
                restore.putOff(question)
                app.toast(type: .error, title: t("common__error"))
            }
            answered()
        }
    }

    private func act(
        _ question: PaykitWalletRestore.Question,
        _ action: @escaping @MainActor @Sendable (PaykitWalletRestore, NativeWallet) async throws -> Void
    ) {
        guard restore.beginAnswering() else { return }
        let started = restore.generation
        Task { @MainActor in
            defer { answered() }
            do {
                try await PaykitWalletService.shared.answerRestore(generation: started, action)
            } catch is CancellationError, WalletError.Closed {
                // A sign-out or wipe ended the answer or closed the wallet; it has nothing to report.
            } catch {
                // After a sign-out or wipe the identity it was for is gone.
                guard restore.generation == started else { return }
                Logger.error("Paykit restore answer failed: \(PaykitWalletService.describe(error))", context: "PaykitRestoreAlert")
                // Asked again on the next visit, not over the error at once.
                restore.putOff(question)
                app.toast(error)
            }
        }
    }

    private func answered() {
        restore.endAnswering()
        present()
    }
}
