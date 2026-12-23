import Foundation
import Paykit

/// The payment method of the foundation: it pays nothing and says so, so the wallet opens, receives and reads without a
/// payment rail. The requests-and-paying flow replaces it with the wallet's rail.
final class PaykitRefusingPaymentMethod: PaymentMethod, @unchecked Sendable {
    /// No idempotency and no history: the SDK itself refuses to pay through this method (`PaymentMethodWithoutLookup`).
    static let declaration = MethodDeclaration(
        idempotent: false,
        idempotencyRetentionMs: nil,
        history: false,
        historyRetentionMs: nil,
        historySurvivesRestore: false,
        longestCompletionMs: 24 * 60 * 60 * 1000,
        paymentTimeToleranceMs: 2 * 60 * 60 * 1000
    )

    static let endpoints: [EndpointSupport] = []

    private static let refusal = "Bitkit does not pay through Paykit yet"

    func selectEndpoints(candidates: [EndpointCandidate], amount _: Amount?) throws -> SelectedEndpoints {
        SelectedEndpoints(payable: [], failures: candidates.map { EndpointFailure(id: $0.id, error: .NotSubmitted(reason: Self.refusal)) })
    }

    func transfer(endpoint _: String, payload _: String, amount _: Amount) throws -> MethodTransfer {
        throw MethodError.NotSubmitted(reason: Self.refusal)
    }

    func pay(payment _: MethodPayment) async throws -> MethodOutcome {
        throw MethodError.NotSubmitted(reason: Self.refusal)
    }

    func payment(attemptId _: String) async throws -> MethodOutcome? {
        nil
    }

    func allowanceHistory(payer _: Data) async throws -> [MethodHandoff]? {
        nil
    }

    func verify(proof _: MethodProof) async throws -> UInt64? {
        nil
    }

    func settlementId(endpoint _: String, proofJson _: Data) throws -> Data? {
        nil
    }
}
