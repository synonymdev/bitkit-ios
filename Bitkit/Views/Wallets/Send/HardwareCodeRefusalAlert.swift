import SwiftUI

/// Says why a hardware wallet doesn't pay a scanned code. `onRead` runs once the user closes it.
struct HardwareCodeRefusalAlert: ViewModifier {
    @EnvironmentObject private var app: AppViewModel

    let onRead: () -> Void

    private var isPending: Bool {
        app.hardwareCodeRefusal == .pending
    }

    func body(content: Content) -> some View {
        content.alert(
            isPending ? t("hardware__send_payment_pending_title") : t("hardware__send_already_paid_title"),
            isPresented: Binding(get: { app.hardwareCodeRefusal != nil }, set: { isPresented in
                if !isPresented {
                    onRead()
                }
            })
        ) {
            Button(t("common__ok")) {}
        } message: {
            Text(isPending ? t("hardware__send_payment_pending_text") : t("hardware__send_already_paid_text"))
        }
    }
}
