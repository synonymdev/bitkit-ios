import Foundation
import Paykit

/// Lets the user send a Paykit payment from savings again after the network refused or dropped it. The retry spends the
/// same coins to the same address, so whichever of its transactions confirms is the payment's only one.
struct PaykitSavingsRetry {
    var host: PaykitRequestsHost = PaykitWalletRequests.shared
    var journal: PaykitMethodJournal = .live
    var sends: PaykitRailOnchainSends = .shared
    /// Whether a fresh sync shows that none of the payment's transactions is out.
    var neverReachedNetwork: (OnchainSendAttempt) async throws -> Bool = {
        try await LightningService.shared.onchainCandidatesNeverReachedNetwork($0)
    }

    /// How long a wallet that is still opening, or waits for keys, has to list the payment's request.
    var requestWait: Duration = .seconds(10)

    /// Whether to offer it: a transaction that may be out is only waited for.
    func isOffered(_ attempt: OnchainSendAttempt) async -> Bool {
        guard attempt.canRetrySamePayment,
              await isOpen(attempt, among: { try await host.incomingRequests() })
        else { return false }
        if attempt.status == .rejected {
            return true
        }
        return await (try? neverReachedNetwork(attempt)) ?? false
    }

    /// Whether to offer to cancel it: always, except while it can be sent again and the wallet lists its request as open until a
    /// deadline, where it ends as on Bitkit 3.2. Any other payment could block the savings for good, also one whose request can't
    /// be read. A cancel spends the payment's own coins, so nothing is paid twice.
    func isCancelOffered(_ attempt: OnchainSendAttempt) async -> Bool {
        guard attempt.canRetrySamePayment, let paysFor = undecidedPayment(attempt)?.paysFor, let request = await listedRequest(paysFor)
        else { return true }
        return request.expiresAt == nil || !Self.isOpen(request) || PaykitWalletPause.shared.stands
    }

    /// Runs right before the broadcast. Keeps the new transaction with the payment, so Paykit learns of it whichever one
    /// confirms.
    func authorize(_ attempt: OnchainSendAttempt) async throws {
        guard let attemptId = attempt.paykitAttemptId, let txids = attempt.recoveryContext?.candidateTxids,
              await isOpen(attempt, among: host.incomingRequestsNow), sends.update(attemptId, { $0.retriedTxids = txids })
        else { throw OnchainSendAttemptError.retryUnavailable }
    }

    /// The last check of the retry, which runs right before the broadcast as the first send's does: the request can end, or
    /// another phone take over, while the transaction waits for the node.
    func submissionCheck(_ attempt: OnchainSendAttempt) async throws -> () throws -> Void {
        guard attempt.paykitAttemptId != nil else { return {} }
        guard let payment = payment(attempt) else { throw OnchainSendAttemptError.retryUnavailable }
        var reviewed: PaykitReviewedRequest?
        if let paysFor = payment.paysFor {
            guard let request = try? await request(paysFor, among: host.incomingRequestsNow) else {
                throw OnchainSendAttemptError.retryUnavailable
            }
            reviewed = host.review(request)
        }
        return { [reviewed] in
            if reviewed?.refusal != nil || PaykitWalletPause.shared.stands {
                throw OnchainSendAttemptError.retryUnavailable
            }
        }
    }

    func paysRequest(_ attempt: OnchainSendAttempt) -> Bool {
        payment(attempt)?.paysFor != nil
    }

    private func payment(_ attempt: OnchainSendAttempt) -> PaykitMethodAttempt? {
        attempt.paykitAttemptId.flatMap { try? journal.attempt($0) }
    }

    /// Whether the payment is undecided, not being released, and its request can still be paid, on this phone: the node sends
    /// it again without Paykit, which refuses every payment once another phone took over.
    private func isOpen(_ attempt: OnchainSendAttempt, among requests: () async throws -> [PaykitIncomingRequest]) async -> Bool {
        guard let payment = undecidedPayment(attempt) else { return false }
        if let paysFor = payment.paysFor {
            guard let request = try? await request(paysFor, among: requests), Self.isOpen(request) else { return false }
        }
        return !PaykitWalletPause.shared.stands
    }

    private func undecidedPayment(_ attempt: OnchainSendAttempt) -> PaykitMethodAttempt? {
        guard attempt.releaseApproved != true, let payment = payment(attempt), payment.state == .submitting else { return nil }
        return payment
    }

    private static func isOpen(_ request: PaykitIncomingRequest) -> Bool {
        request.isAskedFor && [.payable, .held, .beingPaid, .mayBePaid].contains(request.status) && !request.isExpired(at: Date())
    }

    /// The request the payment is for, unless it is a period its subscription no longer asks for.
    private func request(_ paysFor: String, among requests: () async throws -> [PaykitIncomingRequest]) async throws -> PaykitIncomingRequest? {
        try await requests().first { $0.id.journalKey == paysFor && $0.isAskedFor }
    }

    /// The request once the wallet lists it, nil when it doesn't have it or still can't tell after `requestWait`.
    private func listedRequest(_ paysFor: String) async -> PaykitIncomingRequest? {
        let deadline = ContinuousClock.now + requestWait
        while true {
            // Asked first: the requests don't tell when some are left out, as while their keys are awaited.
            let isWhole = await (try? host.listedRequests()) != nil
            if let requests = try? await host.incomingRequests() {
                let request = requests.first { $0.id.journalKey == paysFor }
                if request != nil || isWhole {
                    return request
                }
            }
            guard ContinuousClock.now < deadline, await (try? Task.sleep(for: .seconds(1))) != nil else { return nil }
        }
    }
}
