import SwiftUI

/// What the user was asked before a payment to a contact with earlier ones still open, and agreed to until the app locks.
struct PaykitPayAgainConsent: Equatable {
    let again: PaykitPayAgain
    let isBeforeLock: () -> Bool

    static func == (lhs: PaykitPayAgainConsent, rhs: PaykitPayAgainConsent) -> Bool {
        lhs.again == rhs.again
    }
}

/// Asks whether to pay a contact beside the payments `again` names, on the sheet of `presentationID` or, without one, on the page. An
/// answer names its `id`, so it never counts for another question.
struct PayAgainPrompt: Identifiable {
    let id = UUID()
    let again: PaykitPayAgain
    let presentationID: UUID?
}

/// Shows `AppViewModel.payAgainPrompt` where it was asked. A Send that pays beside an earlier payment closes once that went through, as
/// long as it `canLeave`.
struct PayAgainAlert: ViewModifier {
    var presentationID: UUID?
    var canLeave: () -> Bool = { false }

    @EnvironmentObject private var activity: ActivityListViewModel
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @State private var probe = SheetDismissalProbe()
    @State private var asked: PayAgainPrompt?
    @State private var isShown = false

    private var prompt: PayAgainPrompt? {
        app.payAgainPrompt.flatMap { $0.presentationID == presentationID ? $0 : nil }
    }

    func body(content: Content) -> some View {
        content
            .background { SheetPresentationObserver(controller: probe) }
            .alert(
                t("wallet__contact_pay_again_title"),
                isPresented: Binding(get: { isShown && asked != nil && asked?.id == prompt?.id }, set: { isPresented in
                    if !isPresented {
                        endAlert()
                    }
                }),
                presenting: asked
            ) { asked in
                Button(t("wallet__contact_pay_again_continue")) {
                    app.answerPayAgain(true, for: asked.id)
                }
                Button(t("wallet__contact_pay_again_check"), role: .cancel) {
                    checkActivity(for: asked)
                }
            } message: { _ in
                Text(t("wallet__contact_pay_again_text"))
            }
            .task(id: prompt?.id) { await present() }
            .onReceive(PaykitWalletRequests.shared.paymentEnds.receive(on: DispatchQueue.main)) { _ in leaveIfPaid() }
            // The earlier payment can go through while the sheet it was asked on makes way for this one, before this one listens.
            .task { leaveIfPaid() }
            .onDisappear {
                if let prompt {
                    app.answerPayAgain(false, for: prompt.id)
                }
            }
    }

    private func leaveIfPaid() {
        if canLeave() {
            app.leavePayingAgain()
        }
    }

    /// iOS drops an alert that opens while another sheet or alert is still shown, such as one that closes.
    private func present() async {
        isShown = false
        asked = prompt
        guard asked != nil else { return }
        while probe.isCovered {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
        }
        isShown = true
    }

    /// One that goes away without a button says no. The button that ended it can answer only after it is gone.
    private func endAlert() {
        guard isShown, let gone = asked else { return }
        isShown = false
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            app.answerPayAgain(false, for: gone.id)
        }
    }

    private func checkActivity(for asked: PayAgainPrompt) {
        guard app.answerPayAgain(false, for: asked.id) else { return }
        sheets.hideSheetBeforePerforming(reason: "Looking for an earlier payment in Activity") {
            activity.resetFilters()
            navigation.navigate(.activityList)
        }
    }
}
