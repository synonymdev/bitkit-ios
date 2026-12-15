import Foundation
import Observation

/// Whether this device takes over signing from the identity's other signer: enrollment asks the user before it calls
/// `restoreOwnSigner`, and waits here for the answer (`PaykitWalletService.confirmSignerTakeover` or
/// `declineSignerTakeover`).
@MainActor
@Observable
final class PaykitSignerTakeover {
    static let shared = PaykitSignerTakeover()

    /// Posted when enrollment starts waiting for the user's answer.
    nonisolated static let pendingNotification = Notification.Name("PaykitSignerTakeoverPending")

    private(set) var isPending = false
    @ObservationIgnored private var isApproved = false

    func ask() {
        isPending = true
        NotificationCenter.default.post(name: Self.pendingNotification, object: nil)
    }

    func approve() {
        isApproved = true
        isPending = false
    }

    func decline() {
        isApproved = false
        isPending = false
    }

    /// Returns the user's yes and clears it, so one yes restores the signer at most once.
    func takeApproval() -> Bool {
        defer { isApproved = false }
        return isApproved
    }
}
