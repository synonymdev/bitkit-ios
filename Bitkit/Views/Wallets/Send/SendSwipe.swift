import Foundation

/// Decides which swipe of a send pays. It belongs to the send and not to a screen: the app lock and the sync overlay replace
/// Confirm while a swipe of it waits, and the new Confirm takes another one.
@MainActor
@Observable
final class SendSwipeOwner {
    private(set) var isPaying = false
    @ObservationIgnored private var latest: UUID?
    @ObservationIgnored fileprivate private(set) var confirmsShown = 0

    /// To be called once by each Confirm of the send, as it first shows.
    func confirmShown() {
        confirmsShown += 1
    }

    /// A new swipe takes the send over from one that does not pay yet. Nil once one pays: that one keeps the send.
    func begin() -> SendSwipe? {
        guard !isPaying else { return nil }
        let id = UUID()
        latest = id
        return SendSwipe(id: id, owner: self, confirmsShown: confirmsShown)
    }

    fileprivate func isLatest(_ id: UUID) -> Bool {
        latest == id
    }

    fileprivate func claim(_ id: UUID) throws {
        guard latest == id else { throw CancellationError() }
        isPaying = true
    }

    fileprivate func end(_ id: UUID) {
        guard latest == id else { return }
        latest = nil
        isPaying = false
    }
}

/// One swipe of a send, from its start until it has paid or ended.
@MainActor
struct SendSwipe {
    fileprivate let id: UUID
    fileprivate let owner: SendSwipeOwner
    fileprivate let confirmsShown: Int

    /// False once a later swipe took the send over.
    var isLatest: Bool {
        owner.isLatest(id)
    }

    /// Whether another Confirm took the place of the one that was swiped. The user can change the payment there.
    var isConfirmReplaced: Bool {
        owner.confirmsShown != confirmsShown
    }

    /// Spares a swipe that was taken over its questions.
    func ensureIsLatest() throws {
        guard isLatest else { throw CancellationError() }
    }

    /// To be called before the first step that reserves or sends anything. From then on no other swipe of the send starts, so
    /// this holds through every later wait, up to the handover.
    func claim() throws {
        try owner.claim(id)
    }

    func end() {
        owner.end(id)
    }
}
