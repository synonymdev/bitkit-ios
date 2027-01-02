import Foundation
import os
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

    /// The attempt the open wallet opened in, which ends as soon as that wallet is to close. One that opens again is waited for.
    var openAttempt: () async -> PaykitOpenAttempt? = {
        guard await PaykitWalletService.shared.nativeWallet != nil else { return nil }
        return await PaykitWalletService.shared.lifecycle.openWallet()?.1
    }

    /// How long the last check waits for its read of the request, as the node does nothing else meanwhile.
    var lastReadLimit: DispatchTimeInterval = .seconds(5)

    /// Whether to offer it: a transaction that may be out is only waited for.
    func isOffered(_ attempt: OnchainSendAttempt) async -> Bool {
        guard attempt.canRetrySamePayment, await isOpen(attempt, among: { try await host.incomingRequests() }) else { return false }
        if attempt.status == .rejected {
            return true
        }
        return await (try? neverReachedNetwork(attempt)) ?? false
    }

    /// Runs right before the broadcast. Keeps the new transaction with the payment, so Paykit learns of it whichever one
    /// confirms.
    func authorize(_ attempt: OnchainSendAttempt) async throws {
        guard let attemptId = attempt.paykitAttemptId, let txids = attempt.recoveryContext?.candidateTxids,
              await isOpen(attempt, among: host.incomingRequestsNow), sends.update(attemptId, { $0.retriedTxids = txids })
        else { throw OnchainSendAttemptError.retryUnavailable }
    }

    /// The last check of the retry, which runs right before the broadcast as the first send's does: the request can end, or
    /// another phone take over, while the transaction waits for the node. It reads the request once more, as the reads of the feed tell
    /// of an end only once they are over, and not when the lists can't be read then. A request's payment also stays with the wallet it was
    /// begun in, as one sent for the first time does.
    func submissionCheck(_ attempt: OnchainSendAttempt) async throws -> () throws -> Void {
        guard attempt.paykitAttemptId != nil else { return {} }
        guard let payment = payment(attempt) else { throw OnchainSendAttemptError.retryUnavailable }
        let payer = host.identity
        var reviewed: PaykitReviewedRequest?
        var opened: PaykitOpenAttempt?
        if let paysFor = payment.paysFor {
            // Asked first, so a close while the request is read counts too.
            opened = await openAttempt()
            guard let request = await request(paysFor, among: host.incomingRequestsNow) else { throw OnchainSendAttemptError.retryUnavailable }
            reviewed = host.review(request)
        }
        return { [reviewed, opened] in
            let isStillOpen = isOpenNow(attempt)
            // After a sign-out nothing tells any more that the request ended.
            let isClosed = reviewed != nil && (host.identity != payer || opened?.isCurrent != true)
            if !isStillOpen || isClosed || reviewed?.refusal != nil || PaykitWalletPause.shared.stands {
                throw OnchainSendAttemptError.retryUnavailable
            }
        }
    }

    func paysFor(_ attempt: OnchainSendAttempt) -> String? {
        payment(attempt)?.paysFor
    }

    private func payment(_ attempt: OnchainSendAttempt) -> PaykitMethodAttempt? {
        attempt.paykitAttemptId.flatMap { try? journal.attempt($0) }
    }

    /// Whether the payment is undecided, not being released, and its request can still be paid, on this phone: the node sends
    /// it again without Paykit, which refuses every payment once another phone took over.
    private func isOpen(_ attempt: OnchainSendAttempt, among requests: () async throws -> [PaykitIncomingRequest]) async -> Bool {
        guard attempt.releaseApproved != true, let payment = payment(attempt), payment.state == .submitting else { return false }
        if let paysFor = payment.paysFor {
            guard let request = await request(paysFor, among: requests),
                  [.payable, .held, .beingPaid, .mayBePaid].contains(request.status), !request.isExpired(at: Date())
            else { return false }
        }
        return !PaykitWalletPause.shared.stands
    }

    /// `isOpen` by lists read now, and again if one changed meanwhile, for the node's queue, whose thread may wait for them. False without
    /// an answer in time.
    private func isOpenNow(_ attempt: OnchainSendAttempt) -> Bool {
        let answer = OSAllocatedUnfairLock(initialState: false)
        let answered = DispatchSemaphore(value: 0)
        let read = Task {
            let isStillOpen = await isOpen(attempt, among: host.settledRequests)
            answer.withLock { $0 = isStillOpen }
            answered.signal()
        }
        guard answered.wait(timeout: .now() + lastReadLimit) == .success else {
            read.cancel()
            return false
        }
        return answer.withLock { $0 }
    }

    /// The request the payment is for, unless it is a period its subscription no longer asks for. One whose record the wallet can't read
    /// now is only listed as it was before, so it doesn't count.
    private func request(_ paysFor: String, among requests: () async throws -> [PaykitIncomingRequest]) async -> PaykitIncomingRequest? {
        try? await requests().first { $0.id.journalKey == paysFor && $0.isAskedFor && !$0.mayBeBehind }
    }
}
