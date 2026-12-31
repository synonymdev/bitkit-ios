import SwiftUI

/// Says why a hardware wallet doesn't pay a scanned code. `onRead` runs once the user closes it.
struct HardwareCodeRefusalAlert: ViewModifier {
    let refusal: HardwareCodeRefusal?
    let onRead: () -> Void

    @State private var probe = SheetDismissalProbe()
    @State private var isPresented = false
    /// Which texts show. They stay while the alert closes, when the refusal is gone already.
    @State private var isPending = false

    /// Whether an alert is in front. A refusal alone doesn't say so, as it can still wait for another sheet to close.
    static var isOnScreen: Bool {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.contains { window in
            var front = window.rootViewController
            while let presented = front?.presentedViewController {
                front = presented
            }
            return front is UIAlertController
        }
    }

    func body(content: Content) -> some View {
        content
            .background { SheetPresentationObserver(controller: probe) }
            .alert(
                isPending ? t("hardware__send_payment_pending_title") : t("hardware__send_already_paid_title"),
                isPresented: Binding(get: { isPresented && refusal != nil }, set: { isPresented in
                    guard !isPresented, self.isPresented else { return }
                    self.isPresented = false
                    onRead()
                })
            ) {
                Button(t("common__ok")) {}
            } message: {
                Text(isPending ? t("hardware__send_payment_pending_text") : t("hardware__send_already_paid_text"))
            }
            .task(id: refusal?.id) { await present() }
    }

    /// iOS drops an alert that opens while another sheet is still shown, such as one for a passphrase or a photo that closes.
    private func present() async {
        isPresented = false
        guard let refusal else { return }
        while probe.isCovered {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
        }
        isPending = refusal.earlier == .pending
        isPresented = true
    }
}
