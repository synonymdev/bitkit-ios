import BitkitCore
import SwiftUI

/// A question of several answers over a review, and the way to its answer.
@MainActor
final class EarlierPaymentAlert: ObservableObject {
    enum Answer: String {
        case sendAgain, view, payAnyway, replace, transferAnyway, cancel

        var title: String {
            switch self {
            case .sendAgain: t("wallet__send_dropped_prompt_again")
            case .view: t("wallet__send_dropped_prompt_view")
            case .payAnyway: t("wallet__send_dropped_prompt_continue")
            case .replace: t("wallet__send_replace_prompt_continue")
            case .transferAnyway: t("lightning__transfer_earlier_continue")
            case .cancel: t("common__dialog_cancel")
            }
        }
    }

    struct Prompt: Equatable {
        var text: String
        /// Without `cancel`, which every question has.
        var answers: [Answer]
    }

    @Published private(set) var prompt: Prompt?
    private var continuation: CheckedContinuation<Answer, Never>?

    /// Waits for the answer. A review that asks already, or is left meanwhile, gets `cancel`.
    func ask(_ prompt: Prompt) async -> Answer {
        guard continuation == nil, !Task.isCancelled else { return .cancel }
        return await withCheckedContinuation {
            continuation = $0
            self.prompt = prompt
        }
    }

    func answer(_ answer: Answer) {
        prompt = nil
        continuation?.resume(returning: answer)
        continuation = nil
    }
}

extension View {
    /// - Parameter generation: The payment under review. A question about one that another replaced ends with `cancel`.
    func earlierPaymentAlert(_ alert: EarlierPaymentAlert, of generation: UUID? = nil) -> some View {
        modifier(EarlierPaymentAlertModifier(alert: alert, generation: generation))
    }
}

private struct EarlierPaymentAlertModifier: ViewModifier {
    @ObservedObject var alert: EarlierPaymentAlert
    let generation: UUID?

    func body(content: Content) -> some View {
        content
            .alert(t("wallet__send_dropped_prompt_title"), isPresented: .constant(alert.prompt != nil), presenting: alert.prompt) { prompt in
                ForEach(prompt.answers, id: \.self) { answer in
                    Button(answer.title) { alert.answer(answer) }
                        .accessibilityIdentifier("EarlierPayment-\(answer.rawValue)")
                }
                Button(EarlierPaymentAlert.Answer.cancel.title, role: .cancel) { alert.answer(.cancel) }
                    .accessibilityIdentifier("EarlierPayment-cancel")
            } message: { prompt in
                Text(prompt.text)
            }
            .onChange(of: generation) { alert.answer(.cancel) }
            // A review that is left waits for no answer
            .onDisappear { alert.answer(.cancel) }
    }
}

extension EarlierPaymentQuestion {
    var textKey: String {
        let key = if isReplaced {
            "wallet__send_replace_prompt_text"
        } else {
            isDropped ? "wallet__send_dropped_prompt_text" : "wallet__send_unknown_prompt_text"
        }
        return amountSats == nil ? key + "_no_amount" : key
    }

    func prompt(amountText: (UInt64) -> String) -> EarlierPaymentAlert.Prompt {
        var answers: [EarlierPaymentAlert.Answer] = switch wayOut {
        case .sendAgain: [.sendAgain]
        case .viewPending, .viewActivity: [.view]
        case .none: []
        }
        if canPayAnyway {
            answers.append(isReplaced ? .replace : .payAnyway)
        }
        let text = t(textKey, variables: ["amount": amountSats.map(amountText) ?? "", "recipient": recipient])
        return EarlierPaymentAlert.Prompt(text: text, answers: answers)
    }
}

/// Asks before a payment to a person whom an earlier payment from Savings may still reach, and does what the user
/// answers. One for each review: an answer counts for the payment it was given for.
@MainActor
final class EarlierPaymentFlow: ObservableObject {
    /// What a review brings for the answers.
    struct Review {
        /// Whether a payment may be sent again, see `OnchainSendAgain.authorize`.
        var authorize: (_ payment: OnchainSendAgain, _ isApproved: Bool) async throws -> PaykitPreciseInstant?
        /// Tells what became of the earlier payment.
        var toast: (Toast.ToastType, _ text: String) -> Void
        var contactName: ([String]) -> String?
        var amountText: (UInt64) -> String
        /// Whether a payment of the request is done, and not only on its way.
        var isPaid: (PaykitPaymentRequest) -> Bool
        /// The PIN or biometrics that a payment of the review needs. Throws when they were not given.
        var authenticate: () async throws -> Void
        /// Throws once the review shows another payment, or was left.
        var ensureIsCurrent: () throws -> Void
        /// Opens Payment Pending for an open send.
        var showPending: (_ txid: String, _ requestId: PaykitPaymentRequest.ID?) async -> Void
        /// Closes the review and opens the activity.
        var showActivity: (OnchainActivity) -> Void
        var close: () -> Void
        /// Tells that the fee is too low and opens the custom fee. Returns false when the rate that works cannot be chosen
        /// there. Only a payment from Savings needs it.
        var raiseFee: (OnchainRefusal) -> Bool = { _ in false }
    }

    /// Why bitkit-core refused the payment under review, where the user can act on it. Nothing was sent.
    enum Refusal {
        case earlierPayment(EarlierPaymentQuestion)
        case parentDropped(OnchainRefusal, txid: String)
        case fee(OnchainRefusal)
    }

    let alert = EarlierPaymentAlert()
    private let earlierPayments: OnchainEarlierPayments
    /// The payment the user goes on with although an earlier one can still go through.
    private var paidAnyway: (payment: OnchainNewPayment, question: EarlierPaymentQuestion)?
    /// The earlier payment that the payment under review did not replace although the user agreed to it.
    private var notReplacedTxid: String?
    /// The transactions that got their note from the payment that is being handed over.
    private var notedTxids: [String] = []

    init(earlierPayments: OnchainEarlierPayments = OnchainEarlierPayments()) {
        self.earlierPayments = earlierPayments
    }

    /// Whether `payment` would be asked about. A payment that starts by itself then waits for a swipe.
    func hasQuestion(before payment: OnchainNewPayment) async -> Bool {
        await earlierPayments.question(before: payment, contactName: { _ in nil }) != nil
    }

    /// What the review of a request says when an allowance left it to the user because of an earlier payment.
    func noteOnRequest(_ requestId: PaykitPaymentRequest.ID, amountText: (UInt64) -> String) async -> String? {
        guard let earlier = await earlierPayments.paymentHolding(requestId) else { return nil }
        return t("wallet__send_held_request_note", variables: [
            "amount": amountText(earlier.value),
            "date": DateFormatterHelpers.formatMonthDay(earlier.timestamp),
        ])
    }

    /// What the review shows for `error`, nil for a reason that it can do nothing about.
    func refusal(of error: Error, for payment: OnchainNewPayment, contactName: ([String]) -> String?) async -> Refusal? {
        guard payment.isFromSavings, case OnchainSendAttemptError.preDispatch = error,
              let reason = OnchainError.of(error), let refusal = reason.refusalOnSend else { return nil }
        switch reason.kind {
        case let .unsettledPayment(txid), let .droppedPayment(txid):
            return await earlierPayments.question(afterRefusalFor: txid, of: payment, contactName: contactName).map { .earlierPayment($0) }
        case let .parentDropped(txid):
            return .parentDropped(refusal, txid: txid)
        default:
            return refusal.minFeeRate == nil ? nil : .fee(refusal)
        }
    }

    /// Shows `refusal` once the refused payment has ended, and does what the user answers. The review stays for another swipe.
    func show(_ refusal: Refusal, of payment: OnchainNewPayment, request: PaykitPaymentRequest?, review: Review) async throws {
        try review.ensureIsCurrent()
        switch refusal {
        case let .earlierPayment(question): try await ask(question, before: payment, request: request, review: review)
        case let .parentDropped(refusal, txid): try await show(refusal, of: txid, review: review)
        case let .fee(refusal):
            if !review.raiseFee(refusal) {
                forgetAnswer()
            }
        }
    }

    /// The next swipe asks again.
    func forgetAnswer() {
        paidAnyway = nil
    }

    /// Returns when `payment` may go on, and whether the user was asked. Throws `CancellationError` when it does not, so that
    /// its swipe resets.
    ///
    /// - Parameter coins: Those the payment is about to spend.
    @discardableResult
    func check(
        _ payment: OnchainNewPayment, spending coins: [OnchainOutpoint] = [], request: PaykitPaymentRequest?, review: Review
    ) async throws -> Bool {
        let question = await earlierPayments.question(before: payment, spending: coins, contactName: review.contactName)
        try review.ensureIsCurrent()
        guard let question else {
            paidAnyway = nil
            return false
        }
        if let paidAnyway, paidAnyway.payment.isSame(as: payment), paidAnyway.question.txid == question.txid,
           paidAnyway.question.isReplaced == question.isReplaced
        {
            return false
        }
        Logger.info("Asking about an earlier payment to the same recipient", context: "EarlierPaymentFlow")
        try await ask(question, before: payment, request: request, review: review)
        return true
    }

    /// Asks and does what the user answers. Returns only when the payment under review goes on.
    private func ask(
        _ question: EarlierPaymentQuestion, before payment: OnchainNewPayment, request: PaykitPaymentRequest?, review: Review
    ) async throws {
        paidAnyway = nil
        let answer = await alert.ask(question.prompt(amountText: review.amountText))
        try review.ensureIsCurrent()
        switch answer {
        case .payAnyway where question.canPayAnyway, .replace where question.canPayAnyway:
            paidAnyway = (payment, question)
            return
        case .sendAgain:
            try await sendAgain(question, insteadOf: request, review: review)
        case .view:
            if case let .viewPending(txid, requestId) = question.wayOut {
                await review.showPending(txid, requestId)
            } else if case let .viewActivity(activity) = question.wayOut {
                review.showActivity(activity)
            }
        default:
            break
        }
        throw CancellationError()
    }

    /// To be called once the payment is approved, right before it is handed over.
    func notePaidAnyway(_ payment: OnchainNewPayment, request: PaykitPaymentRequest?) async {
        notedTxids = []
        guard let paidAnyway, paidAnyway.payment.isSame(as: payment) else { return }
        notedTxids = await earlierPayments.payAnyway(paidAnyway.question, request: request)
    }

    /// As `notePaidAnyway`, for a review that may show another payment by then: that one is neither noted nor made.
    func notePaidAnyway(
        _ payment: OnchainNewPayment, request: PaykitPaymentRequest?, ensureIsCurrent: () throws -> Void
    ) async throws {
        await notePaidAnyway(payment, request: request)
        do {
            try ensureIsCurrent()
        } catch {
            takeBackNote()
            throw error
        }
    }

    /// To be called when the payment noted by `notePaidAnyway` was not made. A note of an earlier payment stays.
    func takeBackNote() {
        guard !notedTxids.isEmpty else { return }
        earlierPayments.takeBackNote(of: notedTxids)
        notedTxids = []
    }

    /// Whether `error` says that a payment was not made: it ended before it was handed over, or came back as failed for good.
    ///
    /// - Parameters:
    ///   - isHandedOver: A Lightning payment was given to the node, or an on-chain one has an outcome.
    ///   - isSubmitted: The node took the Lightning payment, so an error is its failure.
    static func wasNotMade(_ error: Error, isHandedOver: Bool, isSubmitted: Bool = false) -> Bool {
        guard isHandedOver else {
            switch error as? OnchainSendAttemptError {
            case nil, .preDispatch, .blocked: return true
            default: return false
            }
        }
        guard !(error is CancellationError) else { return false }
        return isSubmitted || PaykitPaymentProofService.submissionSentNothing(error)
    }

    /// To be called with the prepared transaction of `payment`, right before it is handed over. Throws when it does not
    /// replace the earlier payment although the user agreed to that.
    func onPrepared(_ prepared: PreparedOnchainSend, for payment: OnchainNewPayment) async throws {
        let question = paidAnyway.flatMap { $0.payment.isSame(as: payment) ? $0.question : nil }
        try await earlierPayments.onPrepared(prepared, for: payment, question: question)
    }

    /// Whether other coins may still replace the earlier payment after `EarlierPaymentNotReplaced`: they are picked once
    /// more, and a send of everything has no others.
    func triesToReplaceAgain(isMaxAmount: Bool) -> Bool {
        let txid = paidAnyway?.question.txid
        paidAnyway = nil
        defer { notReplacedTxid = txid }
        return !isMaxAmount && txid != nil && txid != notReplacedTxid
    }

    private func sendAgain(_ question: EarlierPaymentQuestion, insteadOf request: PaykitPaymentRequest?, review: Review) async throws {
        do {
            // Before the PIN, so that nobody enters it for a payment that is refused
            try await earlierPayments.checkSendAgain(question, authorize: review.authorize)
            try review.ensureIsCurrent()
            try await review.authenticate()
            try review.ensureIsCurrent()
            let outcome = try await earlierPayments.sendAgain(question, insteadOf: request, authorize: review.authorize)
            let isAccepted = if case .accepted = outcome {
                true
            } else {
                false
            }
            review.toast(isAccepted ? .success : .info, t(isAccepted ? "wallet__send_again_sent" : "wallet__send_again_unknown"))
            // The toast is for the earlier payment, whatever is on the screen by now
            try review.ensureIsCurrent()
            if let activity = question.activity {
                review.showActivity(activity)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try await showFailure(error, request: request, review: review)
        }
    }

    private func showFailure(_ error: Error, request: PaykitPaymentRequest?, review: Review) async throws {
        Logger.warn("Did not send an earlier payment again: \(OnchainWalletService.redacted(error))", context: "EarlierPaymentFlow")
        if case PaykitAllowanceError.paymentAlreadyRecorded = error, let request {
            // The person is being paid through the request, so both ways to pay are closed
            let isPaid = review.isPaid(request)
            review.toast(
                .warning, t(isPaid ? "subscriptions__allowance_request_already_paid" : "subscriptions__allowance_payment_in_progress")
            )
            try review.ensureIsCurrent()
            review.close()
            return
        }
        let refusal = OnchainEarlierPayments.refusal(of: error)
        if let refusal, let txid = refusal.earlierTxid {
            try review.ensureIsCurrent()
            try await show(refusal, of: txid, review: review)
            return
        }
        let isOfRequest = error is PaykitPaymentRequestError || error is PaykitAllowanceError
        review.toast(.error, refusal?.text ?? t(isOfRequest ? "other__try_again" : "wallet__send_again_failed"))
    }

    /// A refusal that ends only once the payment `txid` is dealt with, with the way to that one.
    private func show(_ refusal: OnchainRefusal, of txid: String, review: Review) async throws {
        let activity = await earlierPayments.activity(of: txid)
        let answer = await alert.ask(EarlierPaymentAlert.Prompt(text: refusal.text, answers: activity == nil ? [] : [.view]))
        try review.ensureIsCurrent()
        if answer == .view, let activity {
            review.showActivity(activity)
        }
    }
}

/// Asks before a transfer to Spending while an earlier one can still go through. One for each screen of a transfer.
@MainActor
final class EarlierTransferFlow: ObservableObject {
    let alert = EarlierPaymentAlert()
    private let earlierPayments: OnchainEarlierPayments
    /// The earlier transfer the user knows about, and transfers anyway.
    private var acceptedTxid: String?

    init(earlierPayments: OnchainEarlierPayments = OnchainEarlierPayments()) {
        self.earlierPayments = earlierPayments
    }

    /// Returns when the transfer may go on, and throws `CancellationError` when it does not.
    func check(
        isFromSavings: Bool, amountText: (UInt64) -> String, showPending: (_ txid: String) async -> Void, showActivity: (OnchainActivity) -> Void
    ) async throws {
        guard let earlier = await earlierPayments.transfer(isFromSavings: isFromSavings), earlier.txid != acceptedTxid else { return }
        Logger.info("Asking about an earlier transfer", context: "EarlierTransferFlow")
        let canView = earlier.isPending || earlier.activity != nil
        let answer = await alert.ask(EarlierPaymentAlert.Prompt(
            text: t("lightning__transfer_earlier_text", variables: ["amount": amountText(earlier.amountSats)]),
            answers: canView ? [.view, .transferAnyway] : [.transferAnyway]
        ))
        switch answer {
        case .transferAnyway:
            acceptedTxid = earlier.txid
            return
        case .view where earlier.isPending:
            await showPending(earlier.txid)
        case .view:
            if let activity = earlier.activity {
                showActivity(activity)
            }
        default:
            break
        }
        throw CancellationError()
    }
}
