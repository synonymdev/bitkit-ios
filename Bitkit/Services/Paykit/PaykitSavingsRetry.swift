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

    /// Whether a wallet that is closed now still opens, so what it holds isn't known yet.
    var isWalletExpected: () -> Bool = { PaykitWalletService.isWalletExpected() }

    /// Whether to offer it: a transaction that may be out is only waited for.
    func isOffered(_ attempt: OnchainSendAttempt) async -> Bool {
        guard attempt.canRetrySamePayment,
              await (try? isOpen(attempt, among: { try await host.incomingRequests() })) ?? false
        else { return false }
        if attempt.status == .rejected {
            return true
        }
        return await (try? neverReachedNetwork(attempt)) ?? false
    }

    /// Whether to offer to cancel it: only once it can't go out again, as on Bitkit 3.2, where its request had to be over. The
    /// approval of a cancel already ends the retry. A request that can't be read isn't over, unless no wallet opens to read it.
    func isCancelOffered(_ attempt: OnchainSendAttempt) async -> Bool {
        do {
            return try await !isOpen(attempt, among: { try await host.incomingRequests() })
        } catch PaykitRequestsError.walletUnavailable {
            return !isWalletExpected()
        } catch {
            return false
        }
    }

    /// Runs right before the broadcast. Keeps the new transaction with the payment, so Paykit learns of it whichever one
    /// confirms.
    func authorize(_ attempt: OnchainSendAttempt) async throws {
        guard let attemptId = attempt.paykitAttemptId, let txids = attempt.recoveryContext?.candidateTxids,
              await (try? isOpen(attempt, among: host.incomingRequestsNow)) ?? false, sends.update(attemptId, { $0.retriedTxids = txids })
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
    /// it again without Paykit, which refuses every payment once another phone took over. Throws when its request can't be read.
    private func isOpen(_ attempt: OnchainSendAttempt, among requests: () async throws -> [PaykitIncomingRequest]) async throws -> Bool {
        guard attempt.releaseApproved != true, let payment = payment(attempt), payment.state == .submitting else { return false }
        if let paysFor = payment.paysFor {
            guard let request = try await request(paysFor, among: requests),
                  [.payable, .held, .beingPaid, .mayBePaid].contains(request.status), !request.isExpired(at: Date())
            else { return false }
        }
        return !PaykitWalletPause.shared.stands
    }

    /// The request the payment is for, unless it is a period its subscription no longer asks for.
    private func request(_ paysFor: String, among requests: () async throws -> [PaykitIncomingRequest]) async throws -> PaykitIncomingRequest? {
        try await requests().first { $0.id.journalKey == paysFor && $0.isAskedFor }
    }
}
