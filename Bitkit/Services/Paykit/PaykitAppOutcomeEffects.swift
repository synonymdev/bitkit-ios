import Foundation
import Paykit

/// What a payment outcome does in the app: a paid one puts the payee on the payment's activity, and the user hears how a
/// payment ended. Registered at launch, before any `receive` can hand Paykit's outcomes to the host.
struct PaykitAppOutcomeEffects: PaykitOutcomeEffects {
    enum Notice: Equatable {
        case paid
        case failed
    }

    private static let context = "PaykitAppOutcomeEffects"

    let linkContact: @Sendable (_ publicKey: String, _ activityId: String) async throws -> Void
    let notify: @Sendable (Notice) async -> Void

    static let live = PaykitAppOutcomeEffects(
        linkContact: { publicKey, activityId in
            // A Lightning payment reaches the activity list only once LDK's payments are synced into it.
            if let payments = await LightningService.shared.listPayments() {
                try await CoreService.shared.activity.syncLdkNodePayments(payments)
            }
            try await CoreService.shared.activity.setContact(publicKey, forActivity: activityId)
        },
        notify: { notice in
            await MainActor.run { show(notice) }
        }
    )

    func apply(_ outcome: PaymentOutcome, payment: PaymentEntry?, attempt: PaykitMethodAttempt?) async throws {
        switch PaykitOutcomeRank(outcome) {
        case .paid:
            await link(payment: payment, attempt: attempt)
            await notify(.paid)
        case .failed:
            await notify(.failed)
        case .open:
            break
        }
    }

    /// The activity a paid attempt made: the payment hash of a Lightning payment, the txid of an on-chain one.
    static func activityId(_ attempt: PaykitMethodAttempt) -> String? {
        switch attempt.rail {
        case .lightning: attempt.paymentHash
        case .onchain: attempt.txid
        case .usdt: nil
        }
    }

    private func link(payment: PaymentEntry?, attempt: PaykitMethodAttempt?) async {
        guard let payment, let attempt, let activityId = Self.activityId(attempt),
              let publicKey = try? PaykitWalletContacts.publicKey(payment.payee)
        else { return }
        // A missing activity must not hold back the outcome: it is acknowledged either way, and the link is only lost.
        do {
            try await linkContact(publicKey, activityId)
        } catch {
            Logger.warn("Paykit payment not linked to its contact: \(error)", context: Self.context)
        }
    }

    @MainActor
    private static func show(_ notice: Notice) {
        guard !ToastWindowManager.areToastsDisabled() else { return }
        switch notice {
        case .paid:
            Haptics.notify(.success)
            ToastWindowManager.shared.showToast(Toast(
                type: .success,
                title: t("wallet__payment_request"),
                description: t("wallet__payment_request_paid"),
                accessibilityIdentifier: "PaymentRequestPaidToast"
            ))
        case .failed:
            Haptics.notify(.error)
            ToastWindowManager.shared.showToast(Toast(
                type: .error,
                title: t("wallet__payment_request"),
                description: t("wallet__payment_request_failed"),
                accessibilityIdentifier: "PaymentRequestFailedToast"
            ))
        }
    }
}
