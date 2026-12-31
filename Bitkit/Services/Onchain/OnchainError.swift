import BitkitCore
import Foundation
import LDKNode

/// Why the on-chain wallet could not build or send a transaction, whichever engine it runs on. It never says whether
/// a transaction went out: only `PreparedOnchainSendNotSubmitted` says that nothing did.
///
/// The backends throw their engine's errors unchanged, so that each keeps its text. Code that acts on the reason
/// reads it with `OnchainError.of`.
struct OnchainError: LocalizedError {
    enum Kind: Equatable {
        case insufficientFunds
        case cannotBuild
        case amountBelowDust(minSats: UInt64)
        /// The wallet names the lowest rate it would build at: whole sat/vB rounded up for the user, and sat/kwu as
        /// named for a caller that asks again.
        case replacementFeeTooLow(minSatsPerVByte: UInt64, minSatPerKwu: UInt64)
        /// The same for a transaction that replaces nothing.
        case feeRateTooLow(minSatsPerVByte: UInt64, minSatPerKwu: UInt64)
        case coinsNotWorthFee
        /// The coins changed since the quote or the preparation: quote again.
        case coinsChanged
        /// Another transaction of the wallet spent a coin that this one needs.
        case coinsSpent
        case tooManyUnconfirmed
        /// A transaction that pays this address has no outcome yet.
        case unsettledPayment(txid: String)
        /// A transaction that pays this address was dropped by the network and can be sent again.
        case droppedPayment(txid: String)
        case parentDropped(txid: String)
        /// The transaction cannot be replaced; a child can speed it up.
        case useCpfp
        /// The payment sent all of its coins and there is no other one that could pay a higher fee.
        case nothingForFee
        /// The transaction may open a Lightning channel, so it goes out only as it is.
        case mayFundChannel
        case hasDescendant(txid: String)
        /// The server refused the transaction and the wallet took it back.
        case refused(reason: String)
        /// The transaction is confirmed or no longer known.
        case gone
        case connection
        /// The wallet is stopped, not open, or still owes a scan.
        case notReady
        case other
    }

    let kind: Kind
    let underlying: (any Error)?

    init(_ kind: Kind, underlying: (any Error)? = nil) {
        self.kind = kind
        self.underlying = underlying
    }

    var errorDescription: String? {
        if underlying is OnchainWalletScanOwed || underlying is OnchainWalletNotOpen {
            return underlying?.localizedDescription
        }
        if let underlying {
            return AppError(error: underlying).errorDescription
        }
        return t("wallet__send_error_create_tx")
    }
}

extension OnchainError {
    init(ldk error: NodeError) {
        let kind: Kind = switch error {
        case .InsufficientFunds: .insufficientFunds
        case .OnchainTxCreationFailed, .InvalidAmount, .WalletOperationFailed: .cannotBuild
        case .TransactionNotFound, .TransactionAlreadyConfirmed: .gone
        case .NotRunning: .notReady
        default: .other
        }
        self.init(kind, underlying: error)
    }

    /// Every case of bitkit-core is named, so that a case it adds has to be placed here before the app builds.
    init(core error: OnchainWalletError) {
        let kind: Kind = switch error {
        case .InsufficientFunds, .NoSpendableOutputs: .insufficientFunds
        case .SigningFailed, .TransactionVerificationFailed, .TransactionTooLarge, .InvalidAddress, .AddressNetworkMismatch, .ZeroAmount:
            .cannotBuild
        case let .AmountBelowDust(minSats): .amountBelowDust(minSats: minSats)
        case let .ReplacementFeeTooLow(minSatPerKwu):
            .replacementFeeTooLow(minSatsPerVByte: Self.satsPerVByte(minSatPerKwu), minSatPerKwu: minSatPerKwu)
        case let .FeeRateTooLow(minSatPerKwu):
            .feeRateTooLow(minSatsPerVByte: Self.satsPerVByte(minSatPerKwu), minSatPerKwu: minSatPerKwu)
        case .UneconomicalOutputs: .coinsNotWorthFee
        case .InputsAlreadySpent: .coinsSpent
        case .UtxoNotSpendable, .PreparedSendExpired, .PreparedSendCancelled: .coinsChanged
        case .TooManyUnconfirmedAncestors: .tooManyUnconfirmed
        case let .UnsettledBroadcastPaysAddress(txid), let .TransactionAlreadyBroadcast(txid): .unsettledPayment(txid: txid)
        case let .DroppedBroadcastPaysAddress(txid): .droppedPayment(txid: txid)
        case let .ParentTransactionDropped(parentTxid): .parentDropped(txid: parentTxid)
        case .TransactionMayFundChannel: .mayFundChannel
        case .TransactionNotOwned, .TransactionNotReplaceable: .useCpfp
        case .NoChangeOutput: .nothingForFee
        case let .TransactionHasDescendant(descendantTxid): .hasDescendant(txid: descendantTxid)
        case .TransactionNotFound, .TransactionAlreadyConfirmed: .gone
        case .Connection, .Timeout, .SyncSuperseded, .SyncFailed: .connection
        case .WalletStopped: .notReady
        case .InvalidMnemonic, .InvalidInput, .InvalidServerUrl, .AccountXpubMismatch, .SeedMismatch, .NetworkMismatch, .StoreCorrupt,
             .StoreUnsupportedVersion, .StoreInUse, .Persistence, .AccountNotRegistered, .AddressTypeAlreadyMonitored, .AddressTypeIsPrimary,
             .AddressTypeNotMonitored, .InvalidIndex, .RevealLimitExceeded, .ServerNetworkMismatch, .FeeRateTooHigh, .TransactionFeeUnknown,
             .PreparedSendAlreadyBroadcast, .FeeEstimateUnavailable, .Internal:
            .other
        }
        self.init(kind, underlying: error)
    }

    private static func satsPerVByte(_ satPerKwu: UInt64) -> UInt64 {
        OnchainWalletService.satsPerVByteCeil(OnchainFeeRate(satPerKwu: satPerKwu))
    }

    /// The reason in the app's terms, nil for an error that is not the wallet's. Also when it stopped a send.
    static func of(_ error: any Error) -> OnchainError? {
        switch error {
        case let error as OnchainError: error
        case let error as OnchainWalletError: OnchainError(core: error)
        case let error as NodeError: OnchainError(ldk: error)
        case let error as PreparedOnchainSendNotSubmitted: of(error.underlying)
        case let OnchainSendAttemptError.preDispatch(underlying): of(underlying)
        case let OnchainSendAttemptError.retryNotBuilt(reason): reason
        case is OnchainWalletNotOpen, is OnchainWalletScanOwed, is OnchainReservedIndexesUnreadable: OnchainError(.notReady, underlying: error)
        default: nil
        }
    }
}
