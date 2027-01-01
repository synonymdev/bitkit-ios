import Foundation

/// Why a payment from Savings could not be sent, in words, and what the user can do about it.
struct OnchainRefusal: Equatable {
    let key: String
    /// The lowest rate in sat/vB that works, to be filled in for the user.
    var minFeeRate: UInt64?
    /// The payment that has to be dealt with first. The same payment fails again until then.
    var earlierTxid: String?

    var text: String {
        t(key, variables: minFeeRate.map { ["rate": String($0)] } ?? [:])
    }
}

extension OnchainError {
    /// For a new payment, of which nothing was sent. Nil for a reason without a text of its own.
    var refusalOnSend: OnchainRefusal? {
        switch kind {
        case let .replacementFeeTooLow(minimum, _): OnchainRefusal(key: "wallet__send_fee_minimum", minFeeRate: minimum)
        case let .feeRateTooLow(minimum, _): OnchainRefusal(key: "wallet__send_fee_too_low", minFeeRate: minimum)
        case let .unsettledPayment(txid), let .droppedPayment(txid):
            OnchainRefusal(key: "wallet__send_error_address_unsettled", earlierTxid: txid)
        case let .parentDropped(txid): OnchainRefusal(key: "wallet__send_error_parent_dropped", earlierTxid: txid)
        case .tooManyUnconfirmed: OnchainRefusal(key: "wallet__send_error_unconfirmed_chain")
        case .coinsNotWorthFee: OnchainRefusal(key: "wallet__send_error_coins_not_worth_fee")
        case .refused: OnchainRefusal(key: "wallet__onchain_rejected")
        default: nil
        }
    }

    /// For the retry of an open payment, whose first copy can still go through.
    var refusalOnRetry: OnchainRefusal? {
        switch kind {
        case let .replacementFeeTooLow(minimum, _): OnchainRefusal(key: "wallet__send_retry_fee_minimum", minFeeRate: minimum)
        case let .feeRateTooLow(minimum, _): OnchainRefusal(key: "wallet__send_fee_too_low", minFeeRate: minimum)
        case let .unsettledPayment(txid): OnchainRefusal(key: "wallet__send_retry_address_unsettled", earlierTxid: txid)
        case let .droppedPayment(txid): OnchainRefusal(key: "wallet__send_retry_address_dropped", earlierTxid: txid)
        case let .parentDropped(txid): OnchainRefusal(key: "wallet__send_error_parent_dropped", earlierTxid: txid)
        case .tooManyUnconfirmed: OnchainRefusal(key: "wallet__send_error_unconfirmed_chain")
        case .mayFundChannel: OnchainRefusal(key: "wallet__send_retry_fee_fixed")
        case .coinsNotWorthFee: OnchainRefusal(key: "wallet__send_error_coins_not_worth_fee")
        case .refused: OnchainRefusal(key: "wallet__send_again_refused")
        default: nil
        }
    }

    /// For a boost of a payment that is on the network. Nothing was sent, and the payment stays as it is.
    var refusalOnBoost: OnchainRefusal? {
        switch kind {
        case let .replacementFeeTooLow(minimum, _): OnchainRefusal(key: "wallet__send_fee_minimum", minFeeRate: minimum)
        case let .feeRateTooLow(minimum, _): OnchainRefusal(key: "wallet__send_fee_too_low", minFeeRate: minimum)
        case let .parentDropped(txid): OnchainRefusal(key: "wallet__send_error_parent_dropped", earlierTxid: txid)
        case let .hasDescendant(txid): OnchainRefusal(key: "wallet__boost_error_descendant", earlierTxid: txid)
        case .tooManyUnconfirmed: OnchainRefusal(key: "wallet__send_error_unconfirmed_chain")
        case .coinsNotWorthFee: OnchainRefusal(key: "wallet__send_error_coins_not_worth_fee")
        case .insufficientFunds: OnchainRefusal(key: "wallet__boost_error_funds")
        case .nothingForFee: OnchainRefusal(key: "wallet__boost_error_no_change")
        case .mayFundChannel, .useCpfp: OnchainRefusal(key: "wallet__boost_error_fee_fixed")
        default: nil
        }
    }

    /// For a dropped payment that is sent again unchanged.
    var refusalOnSendAgain: OnchainRefusal? {
        switch kind {
        case let .parentDropped(txid): OnchainRefusal(key: "wallet__send_error_parent_dropped", earlierTxid: txid)
        case .coinsSpent: OnchainRefusal(key: "wallet__send_again_coins_spent")
        case .coinsChanged: OnchainRefusal(key: "wallet__send_again_later")
        case .gone: OnchainRefusal(key: "wallet__send_again_not_dropped")
        case .refused: OnchainRefusal(key: "wallet__send_again_refused")
        default: nil
        }
    }
}
