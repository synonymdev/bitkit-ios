import Foundation
import Paykit

/// A credit `confirmPayment` refused until the user accepts the double-credit risk its refusal names (Paykit spec 8.1).
struct PaykitCreditQuestion: Equatable {
    enum Risk: Equatable {
        /// `maybe_credited`: another occurrence may already hold an unseen credit.
        case maybeCredited
        /// `settlement_bucket_full`: the settlement mark can't be written, so a second credit stays possible.
        case unmarkedCredit

        init?(code: String) {
            switch code {
            case "maybe_credited": self = .maybeCredited
            case "settlement_bucket_full": self = .unmarkedCredit
            default: return nil
            }
        }
    }

    let record: Data
    let risk: Risk
}

/// What the requests host reads and asks of the credit questions.
struct PaykitCreditAsking: Sendable {
    var details: @Sendable (_ record: Data) async -> ReceiptDetails?
    /// Asks unless `isCurrent`, read on the main actor with the question, says the identity left meanwhile.
    var ask: @Sendable (_ question: PaykitCreditQuestion, _ isCurrent: @escaping @Sendable () -> Bool) async -> Void

    static let live = PaykitCreditAsking(
        details: { await PaykitCreditQuestions.shared.details(for: $0) },
        ask: { question, isCurrent in
            await MainActor.run {
                guard isCurrent() else { return }
                PaykitCreditQuestions.shared.ask(question)
            }
        }
    )
}

/// The credits waiting for the user's yes, and the risks already accepted per record: one credit can need both, and a
/// later call keeps every flag confirmed for its record.
@MainActor @Observable
final class PaykitCreditQuestions {
    static let shared = PaykitCreditQuestions()

    private(set) var question: PaykitCreditQuestion?
    @ObservationIgnored private var accepted: [Data: Set<PaykitCreditQuestion.Risk>] = [:]
    @ObservationIgnored private var dismissed: Set<Data> = []

    /// The details a credit of `record` passes, with every risk the user accepted for it.
    func details(for record: Data) -> ReceiptDetails? {
        guard let risks = accepted[record] else { return nil }
        return ReceiptDetails(unmarkedCreditConfirmed: risks.contains(.unmarkedCredit), maybeCreditedConfirmed: risks.contains(.maybeCredited))
    }

    /// Asks once per record and launch; a later no leaves the credit open, as it was.
    func ask(_ asked: PaykitCreditQuestion) {
        guard question == nil, !dismissed.contains(asked.record) else { return }
        question = asked
    }

    func accept() -> Data? {
        guard let question else { return nil }
        accepted[question.record, default: []].insert(question.risk)
        self.question = nil
        return question.record
    }

    func dismiss() {
        guard let question else { return }
        dismissed.insert(question.record)
        self.question = nil
    }

    func reset() {
        question = nil
        accepted = [:]
        dismissed = []
    }
}
