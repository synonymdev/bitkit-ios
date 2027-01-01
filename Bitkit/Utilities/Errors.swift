import Foundation

enum CustomServiceError: LocalizedError {
    case nodeNotSetup
    case nodeNotStarted
    case onchainWalletNotInitialized
    case mnemonicNotFound
    case vssAuthRequired
    case nodeStillRunning
    case wipeInProgress
    case onchainWalletStillRunning
    case invalidNodeSigningMessage
    case currencyRateUnavailable

    var errorDescription: String? {
        switch self {
        case .nodeNotSetup:
            return "Node is not setup"
        case .nodeNotStarted:
            return "Node is not started"
        case .onchainWalletNotInitialized:
            return "Onchain wallet not created"
        case .mnemonicNotFound:
            return "Mnemonic not found"
        case .vssAuthRequired:
            return "VSS requires LNURL-auth"
        case .nodeStillRunning:
            return "Node is still running"
        case .wipeInProgress:
            return "Wallet wipe in progress"
        case .onchainWalletStillRunning:
            return "Onchain wallet is still running"
        case .invalidNodeSigningMessage:
            return "Invalid node signing message"
        case .currencyRateUnavailable:
            return "Currency rate unavailable"
        }
    }
}

enum KeychainError: LocalizedError {
    case failedToSave
    case failedToSaveAlreadyExists
    case failedToDelete
    case failedToLoad
    case keychainWipeNotAllowed

    var errorDescription: String? {
        switch self {
        case .failedToSave:
            return "Failed to save to keychain"
        case .failedToSaveAlreadyExists:
            return "Failed to save to keychain: item already exists"
        case .failedToDelete:
            return "Failed to delete from keychain"
        case .failedToLoad:
            return "Failed to load from keychain"
        case .keychainWipeNotAllowed:
            return "Keychain wipe not allowed"
        }
    }
}

enum PaymentTimeoutError: Error {
    case timedOut
}

/// An error with a message that can be displayed to end users
struct AppError: LocalizedError {
    static let genericMessage = "App Error"

    let message: String
    let debugMessage: String?
    let paymentFailureReason: PaymentFailureReason?
    /// The original error this was wrapped from, when known. Preserved so callers can unwrap and
    /// inspect the underlying error (e.g. `isTrezorUserCancellation()`) after it has been boxed by
    /// `ServiceQueue` into a generic `AppError`.
    let underlyingError: Error?

    var errorDescription: String? {
        return t(message)
    }

    var isGeneric: Bool {
        return message == Self.genericMessage
    }

    /// Pass any error to get a translated error message
    /// - Parameter error: any error
    init(error: Error) {
        if let appError = error as? AppError {
            self = appError
            return
        }

        if error is DuplicateLightningPayment {
            self.init(message: "Duplicate payment", debugMessage: error.localizedDescription, underlyingError: error)
            return
        }

        if error is InvalidBolt11 {
            self.init(message: "Invalid invoice", debugMessage: nil, underlyingError: error)
            return
        }

        // TODO: support all message types in switch case
        // CalculateFeeError
        // CannotConnectError
        // DescriptorError
        // EsploraError
        // PersistenceError

        self.init(message: Self.genericMessage, debugMessage: error.localizedDescription, underlyingError: error)
    }

    init(message: String, debugMessage: String?, underlyingError: Error? = nil, paymentFailureReason: PaymentFailureReason? = nil) {
        self.message = message
        self.debugMessage = debugMessage
        self.underlyingError = underlyingError
        self.paymentFailureReason = paymentFailureReason
    }

    init(paymentFailureReason reason: PaymentFailureReason?) {
        underlyingError = nil
        debugMessage = reason.map { String(describing: $0) } ?? "Unknown payment failure reason"
        message = PaymentFailureReason.userMessageKey(for: reason)
        paymentFailureReason = reason
    }

    init(serviceError: CustomServiceError) {
        underlyingError = serviceError
        paymentFailureReason = nil
        switch serviceError {
        case .nodeNotSetup:
            message = "Node is not setup"
            debugMessage = nil
        case .nodeNotStarted:
            message = "Node is not started"
            debugMessage = nil
        case .onchainWalletNotInitialized:
            message = "Onchain wallet not created"
            debugMessage = nil
        case .mnemonicNotFound:
            message = "Mnemonic not found"
            debugMessage = nil
        case .vssAuthRequired:
            message = "VSS requires LNURL-auth"
            debugMessage = nil
        case .nodeStillRunning:
            message = "Node is still running"
            debugMessage = nil
        case .wipeInProgress:
            message = "Wallet wipe in progress"
            debugMessage = nil
        case .onchainWalletStillRunning:
            message = "Onchain wallet is still running"
            debugMessage = nil
        case .invalidNodeSigningMessage:
            message = "Invalid node signing message"
            debugMessage = nil
        case .currencyRateUnavailable:
            message = "Currency rate unavailable"
            debugMessage = nil
        }

        Logger.error("\(message) [\(debugMessage ?? "")]", context: "service error")
    }

    //    private init(bdkError: Error) {
    //        message = "Onchain wallet error"
    //        debugMessage = bdkError.localizedDescription
    //
    //
    //
    //        Logger.error("\(message) [\(debugMessage ?? "")]", context: "BdkError")
    //    }
}
