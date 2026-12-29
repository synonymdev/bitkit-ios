import Foundation
import Observation
import Paykit
import SwiftUI

/// Opens Send for each new payable request once, when nothing else is on screen, at every trigger a feed read
/// included, as master does after each refresh. It runs one check at a time: a trigger while one runs asks for one more
/// run after it, so no trigger cancels a check or is dropped. Leaving the scene or a reset cancels it.
@Observable @MainActor
final class PaymentRequestPresenter {
    /// What a check reads live from the scene, never a snapshot taken when it started.
    struct Live<Session: Equatable> {
        /// The active Paykit session, if any.
        var session: @MainActor () -> Session?
        var identity: @MainActor (Session) -> String
        /// The identity of the wallet's last complete feed read: before one under the session's identity, the stored
        /// requests may miss what arrived while the app was closed.
        var lastFeedReadIdentity: @MainActor () -> String?
        /// Everything else a payment request waits for, sheets included.
        var isReady: @MainActor () -> Bool
        var present: @MainActor (PaykitIncomingRequest, [PaykitDestination]) -> Void
    }

    @ObservationIgnored private var check: Task<Void, Never>?
    @ObservationIgnored private var rerunRequested = false
    /// Those that opened by themselves and couldn't be prepared, or whose Send the user closed before. They wait in the list, or
    /// each closing of Send would open them again.
    @ObservationIgnored private var failed: Set<PaykitIncomingRequest.ID> = []
    private let host: PaykitRequestsHost
    private let shown: PaykitShownRequests

    init(host: PaykitRequestsHost = PaykitWalletRequests.shared, shown: PaykitShownRequests = .keychain) {
        self.host = host
        self.shown = shown
    }

    /// The requests nothing has paid yet that weren't shown before. A request that may already be paid waits in the list,
    /// where the user opens it on purpose, as does one an Allowance may still pay.
    static func unshown(_ requests: [PaykitIncomingRequest], shown: Set<PaykitIncomingRequest.ID>) -> [PaykitIncomingRequest] {
        requests.filter { $0.status == .payable && !$0.awaitsAutomaticPayment && !shown.contains($0.id) }
    }

    /// Runs a check, or one more after the running one. Returns the check that covers this trigger, for tests.
    @discardableResult
    func presentIfReady(_ live: Live<some Equatable>) -> Task<Void, Never>? {
        if let check {
            rerunRequested = true
            return check
        }
        let task = Task { await self.runChecks(live) }
        check = task
        return task
    }

    /// The request opened by itself, and Send closed as it couldn't be prepared or the user closed it.
    func openingFailed(_ id: PaykitIncomingRequest.ID) {
        failed.insert(id)
    }

    /// Those that failed may open by themselves again: the app came back to the front, or has a new session.
    func forgetFailed() {
        failed = []
    }

    /// A sign-out or identity switch: its check presents nothing. What each identity was shown stays with it.
    func reset() {
        forgetFailed()
        check?.cancel()
        check = nil
        rerunRequested = false
    }

    private func runChecks(_ live: Live<some Equatable>) async {
        repeat {
            guard !Task.isCancelled else { return }
            rerunRequested = false
            await runCheck(live)
        } while rerunRequested && !Task.isCancelled
        if !Task.isCancelled {
            check = nil
        }
    }

    /// Presents only under the session it captured, still ready after the read, once a read under its identity brought
    /// the stored requests up to date: checked before reading them too, so what it reads always postdates that read.
    private func runCheck(_ live: Live<some Equatable>) async {
        guard let session = live.session() else { return }
        let identity = live.identity(session)
        guard PubkyPublicKeyFormat.matches(live.lastFeedReadIdentity(), identity),
              let requests = try? await host.incomingRequests(),
              !Task.isCancelled,
              live.session() == session,
              PubkyPublicKeyFormat.matches(live.lastFeedReadIdentity(), identity)
        else { return }
        // Only what belongs to a request or subscription the wallet still lists is kept, as master prunes them. It lists a
        // blocked payee's too, or they would open again once the payee is unblocked, and nothing goes while it can't read all
        // it has. A period that is paid or expired goes, as it never opens again and a subscription can have many.
        let over = Set(requests.filter { $0.period != nil && [.paid, .expired].contains($0.status) }.map(\.id))
        if !shown.load(identity).isSubset(of: Set(requests.map(\.id)).subtracting(over)), let listed = try? await host.listedRequests() {
            guard !Task.isCancelled, live.session() == session else { return }
            let stored = shown.load(identity)
            let kept = stored.filter { listed.contains($0.request) && !over.contains($0) }
            if kept != stored {
                shown.save(kept, identity)
            }
        }
        // Send marks its request shown once it appears, so one that never came up, or can't be paid yet, opens later.
        for request in Self.unshown(requests, shown: shown.load(identity)) where !failed.contains(request.id) {
            guard live.isReady() else { return }
            let destinations = try? await host.destinations(of: request)
            guard !Task.isCancelled, live.session() == session else { return }
            guard let destinations, !destinations.isEmpty else { continue }
            // It waits in the list as well: only here does Paykit tell that a subscription's payment may already be made.
            guard request.warningKeys(payingAt: destinations).isEmpty else { continue }
            guard live.isReady() else { return }
            // The answer can take long. A deletion of the contact leaves their requests in the list meanwhile.
            guard !shown.load(identity).contains(request.id) else { continue }
            return live.present(request, destinations)
        }
    }
}

extension View {
    /// Runs `action` when the list has a request to pay that it didn't have before. A subscription's payment falls due
    /// without a feed read.
    func onNewPaymentRequest(in requests: PaymentRequestsModel, perform action: @escaping () -> Void) -> some View {
        onChange(of: requests.pending.map(\.id)) { before, now in
            if !Set(now).isSubset(of: before) {
                action()
            }
        }
    }
}
