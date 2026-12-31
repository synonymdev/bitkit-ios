import SwiftUI

/// What the user was asked before a payment to a contact with earlier ones still open, and agreed to until the app locks.
struct PaykitPayAgainConsent: Equatable {
    let again: PaykitPayAgain
    let isBeforeLock: () -> Bool

    static func == (lhs: PaykitPayAgainConsent, rhs: PaykitPayAgainConsent) -> Bool {
        lhs.again == rhs.again
    }
}

/// Asks whether to pay a contact beside the payments `again` names, on the sheet of `presentationID` or, without one, on the page.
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
    @State private var shownId: UUID?

    private var promptId: UUID? {
        guard let prompt = app.payAgainPrompt, prompt.presentationID == presentationID else { return nil }
        return prompt.id
    }

    func body(content: Content) -> some View {
        content
            .background { SheetPresentationObserver(controller: probe) }
            .alert(
                t("wallet__contact_pay_again_title"),
                isPresented: Binding(get: { shownId != nil && shownId == promptId }, set: { isPresented in
                    if !isPresented {
                        endAlert()
                    }
                })
            ) {
                Button(t("wallet__contact_pay_again_continue")) {
                    app.answerPayAgain(true)
                }
                Button(t("wallet__contact_pay_again_check"), role: .cancel) {
                    checkActivity()
                }
            } message: {
                Text(t("wallet__contact_pay_again_text"))
            }
            .task(id: promptId) { await present() }
            .onReceive(PaykitWalletRequests.shared.paymentEnds.receive(on: DispatchQueue.main)) { _ in
                if canLeave() {
                    app.leavePayingAgain()
                }
            }
            .onDisappear {
                if promptId != nil {
                    app.answerPayAgain(false)
                }
            }
    }

    /// iOS drops an alert that opens while another sheet or alert is still shown, such as one that closes.
    private func present() async {
        shownId = nil
        guard let promptId else { return }
        while probe.isCovered {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
        }
        shownId = promptId
    }

    /// One that goes away without a button says no. The button that ended it can answer only after it is gone.
    private func endAlert() {
        guard let goneId = shownId else { return }
        shownId = nil
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            if promptId == goneId {
                app.answerPayAgain(false)
            }
        }
    }

    private func checkActivity() {
        app.answerPayAgain(false)
        sheets.hideSheetBeforePerforming(reason: "Looking for an earlier payment in Activity") {
            activity.resetFilters()
            navigation.navigate(.activityList)
        }
    }
}
