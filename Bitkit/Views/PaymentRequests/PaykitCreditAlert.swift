import SwiftUI

/// Asks before a received payment is credited at a risk of counting it twice (`PaykitCreditQuestions`).
struct PaykitCreditAlert: ViewModifier {
    @State private var questions = PaykitCreditQuestions.shared
    /// The question on screen. Each one is presented anew once the last alert left, so a second risk asked for the same
    /// record straight after the first still shows.
    @State private var shown: PaykitCreditQuestion?

    func body(content: Content) -> some View {
        content
            .alert(t("paykit__credit_title"), isPresented: isShown, presenting: shown) { _ in
                Button(t("paykit__credit_confirm")) {
                    guard let record = questions.accept() else { return }
                    // The record is this identity's: after a sign-out or wipe, another identity's wallet never credits it.
                    let identity = PaykitWalletService.openWalletIdentity
                    Task.detached { await PaykitWalletService.shared.creditAccepted(record, identity: identity) }
                }
                Button(t("common__later"), role: .cancel) { questions.dismiss() }
            } message: { asked in
                Text(t(asked.risk == .maybeCredited ? "paykit__credit_maybe_credited_text" : "paykit__credit_unmarked_text"))
            }
            .onAppear { present() }
            .onChange(of: questions.question) { present() }
    }

    private var isShown: Binding<Bool> {
        Binding(get: { shown != nil }, set: { isShown in
            if !isShown {
                shown = nil
                // The next alert waits until this one has left.
                Task { @MainActor in present() }
            }
        })
    }

    private func present() {
        // A sign-out or wipe took the question away.
        if questions.question == nil {
            shown = nil
        }
        guard shown == nil else { return }
        shown = questions.question
    }
}
