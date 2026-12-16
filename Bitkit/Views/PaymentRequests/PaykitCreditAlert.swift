import SwiftUI

/// Asks before a received payment is credited at a risk of counting it twice (`PaykitCreditQuestions`).
struct PaykitCreditAlert: ViewModifier {
    @State private var questions = PaykitCreditQuestions.shared

    func body(content: Content) -> some View {
        let question = questions.question
        content.alert(
            t("paykit__credit_title"),
            isPresented: Binding(get: { question != nil }, set: { _ in }),
            presenting: question
        ) { _ in
            Button(t("paykit__credit_confirm")) {
                guard let record = questions.accept() else { return }
                Task.detached { await PaykitWalletRequests.shared.creditAccepted(record) }
            }
            Button(t("common__later"), role: .cancel) { questions.dismiss() }
        } message: { asked in
            Text(t(asked.risk == .maybeCredited ? "paykit__credit_maybe_credited_text" : "paykit__credit_unmarked_text"))
        }
    }
}
