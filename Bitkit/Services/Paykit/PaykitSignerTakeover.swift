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

    private struct Approval {
        let identity: String
        let attempt: PaykitOpenAttempt
    }

    private(set) var isPending = false
    /// Counts the noes, so an enrollment that ran across one doesn't ask again.
    @ObservationIgnored private(set) var declines = 0
    @ObservationIgnored private var pendingIdentity: String?
    @ObservationIgnored private var approval: Approval?

    func ask(identity: String, unlessDeclinedSince declined: Int? = nil) {
        guard declined.map({ $0 == declines }) ?? true else { return }
        pendingIdentity = identity
        isPending = true
        NotificationCenter.default.post(name: Self.pendingNotification, object: nil)
    }

    /// The yes holds for the identity that asked, and only within `attempt`. Returns whether a question was open.
    @discardableResult
    func approve(attempt: PaykitOpenAttempt) -> Bool {
        approval = pendingIdentity.map { Approval(identity: $0, attempt: attempt) }
        pendingIdentity = nil
        isPending = false
        return approval != nil
    }

    /// Clears a question an open wallet no longer needs; unlike a no, it leaves later enrollments free to ask.
    func clearQuestion() {
        pendingIdentity = nil
        isPending = false
    }

    func decline() {
        declines += 1
        approval = nil
        pendingIdentity = nil
        isPending = false
    }

    /// Whether the yes is for this identity and attempt; any yes is cleared, so one restores the signer at most once.
    func takeApproval(identity: String, attempt: PaykitOpenAttempt) -> Bool {
        defer { approval = nil }
        guard let approval else { return false }
        return approval.identity == identity && approval.attempt === attempt && attempt.isCurrent
    }

    /// Clears a yes the start it was given for did not use.
    func dropApproval(for attempt: PaykitOpenAttempt) {
        if approval?.attempt === attempt {
            approval = nil
        }
    }
}
