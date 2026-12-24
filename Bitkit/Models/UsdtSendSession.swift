import BitkitCore
import BreezSdkSpark
import Foundation

/// One opening of the USDT send sheet. The sheet's owner keeps it, since the app lock rebuilds the view: a payment and its
/// result stay until the sheet closes.
@Observable
final class UsdtSendSession {
    /// Names the one payment this opening makes, for `UsdtSendAttempts`.
    let id = UUID()
    /// The payment once it was swiped; nil again when a view shows that it surely failed.
    var payment: UsdtSendPayment?
}

/// A USDT payment from its review to its result, from the USDT balance or from Spending.
@Observable
final class UsdtSendPayment {
    /// What the sheet had entered at the swipe, for a view made anew since.
    struct Entry {
        let initialRecipient: String
        let initialAmount: String
        let recipient: String
        let amount: String
        let destination: UsdtDestination
        let fundingSource: SendFundingSource
        let isSourcePicked: Bool
        let isMaximumAmount: Bool
        let fixedAmountRecipient: String?
    }

    var entry: Entry?
    var quote: UsdtQuote?
    var spendingQuote: SparkCrossChainQuote?
    var spendingPayment: BreezSdkSpark.Payment?
    /// The recipient of a Spending send whose outcome isn't on screen yet (see `finishCrossChainSend`).
    var unfinishedSpendingRecipient: String?
    /// A quote or the send is running; after the send, until its result shows.
    var isBusy = false
    var isSubmitted = false
    var error: String?
    var submissionError: UsdtSendView.SubmissionFailure?

    /// Whether a swiped payment is still being sent or was sent.
    var isRunning: Bool {
        isBusy || isSubmitted
    }
}

/// The USDT sends that were started, from either balance, by the ID of their sheet's opening. The wallets check it where
/// they pay, so an opening never pays twice, even when its review shows again.
@MainActor
final class UsdtSendAttempts {
    static let shared = UsdtSendAttempts()

    private var startedIds: Set<UUID> = []

    /// Starts the send `id`; false when it was started before. A send without an ID belongs to no sheet and is not held.
    func start(_ id: UUID?) -> Bool {
        guard let id else { return true }
        return startedIds.insert(id).inserted
    }

    /// Lets the send `id` be tried again, once it surely paid nothing.
    func release(_ id: UUID?) {
        guard let id else { return }
        startedIds.remove(id)
    }
}
