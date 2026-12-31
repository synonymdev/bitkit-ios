import Foundation

/// A payment from Savings that goes out once more as another transaction, `txid`, which takes the place of the earlier
/// ones.
struct OnchainReplacement {
    let txid: String
    /// Every transaction of the payment known before, oldest first.
    let earlierTxids: [String]
    let address: String
    let walletIndex: Int
    /// False when the payment is known not to be a transfer to Spending.
    let mayFundSpending: Bool
}

/// What to do with a transaction ID that was handed on, once the end of its broadcast is known. Neither is cut short when
/// the caller is cancelled, and a failure is only logged.
struct OnchainHandedOn {
    /// The transaction was provably not handed over: its ID is taken out again.
    var onNotSent: @Sendable () async -> Void = {}
    /// A server refused it. Another node can still have it, so its ID stays beside the earlier ones.
    var onRefused: @Sendable () async -> Void = {}

    /// Tells how the broadcast ended that threw `failure`.
    func tell(_ failure: PreparedOnchainSendNotSubmitted) async {
        if case .refused = OnchainError.of(failure)?.kind {
            await onRefused()
        } else {
            await onNotSent()
        }
    }
}

/// Saves the new transaction ID beside the earlier ones with whatever follows the payment by its ID, right before the
/// broadcast. Throws when that could not be saved, or what is followed could not be read: then nothing may be sent.
typealias OnchainHandOn = @Sendable (OnchainReplacement) async throws -> OnchainHandedOn

/// What follows payments from Savings by their transaction ID: transfers to Spending and the Spark exit.
enum OnchainPaymentFollowers {
    static let handOn: OnchainHandOn = { replacement in
        // A payment is one or the other, so one record is written
        if replacement.mayFundSpending, let deposit = try await SparkSentDeposits.handOn(replacement) {
            return deposit
        }
        return try await SparkExitManager.shared.handOnFunding(replacement) ?? OnchainHandedOn()
    }
}
