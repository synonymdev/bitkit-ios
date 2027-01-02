import Foundation

struct HardwarePaymentInProgressError: LocalizedError, Equatable {
    var errorDescription: String? {
        t("wallet__payment_request_in_progress")
    }
}

/// Allows one hardware signing and payment at a time per wallet, across recreated send sheets.
@MainActor
final class HardwarePaymentOwnership {
    static let shared = HardwarePaymentOwnership()

    private var walletsInProgress: Set<String> = []

    /// Cancellation does not release ownership until the original operation has finished its cleanup.
    func withHardwarePaymentOwnership<T>(walletId: String, operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard walletsInProgress.insert(walletId).inserted else {
            throw HardwarePaymentInProgressError()
        }
        defer { walletsInProgress.remove(walletId) }
        return try await operation()
    }
}
