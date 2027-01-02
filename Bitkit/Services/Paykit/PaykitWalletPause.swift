import Combine
import Foundation
import os
import Paykit

/// Whether this phone's Paykit wallet stands still because it was restored on another phone. Paykit then refuses every payment,
/// send, read and backup from here with the code `paused`, while what the wallet held stays readable. Only the user takes it
/// back, see `PaykitTakeBack`.
final class PaykitWalletPause: Sendable {
    static let shared = PaykitWalletPause()

    static let changedNotification = Notification.Name("PaykitWalletPauseChanged")
    /// One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let changedPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: changedNotification)
        .map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()

    private let state = OSAllocatedUnfairLock(initialState: (stands: false, version: 0))

    /// Stays as it is while the wallet is closed, so what tells of it doesn't go and come back.
    var stands: Bool {
        state.withLock { $0.stands }
    }

    /// Rises with each `set`, as at every opening of a wallet.
    var version: Int {
        state.withLock { $0.version }
    }

    /// With a `version` only while that is the current one, so a wallet's late answer doesn't count for another one opened since.
    func set(_ stands: Bool, at version: Int? = nil) {
        let isChanged = state.withLock { state in
            guard version == nil || version == state.version else { return false }
            defer { state = (stands, state.version + 1) }
            return state.stands != stands
        }
        if isChanged {
            if stands {
                PaykitStoreBackups.shared.forgetLast()
            }
            NotificationCenter.default.post(name: Self.changedNotification, object: nil)
        }
    }

    /// Whether `error` is the refusal of a wallet that stands still, which it does from then on. With a `version` as in `set`.
    @discardableResult
    func isTold(by error: Error, at version: Int? = nil) -> Bool {
        guard Self.isRefusal(error) else { return false }
        set(true, at: version)
        return true
    }

    /// Whether `error` is the refusal of a wallet that stood still. Also one that ends only after the wallet was taken back.
    static func isRefusal(_ error: Error) -> Bool {
        if case PaykitRequestsError.walletPaused = error {
            return true
        }
        guard case let WalletError.Recovery(failure) = error else { return false }
        return failure.code() == "paused"
    }
}

/// This phone carries on with the wallet that was restored on another one, which stands still in its turn. Only the user's tap
/// runs it.
struct PaykitTakeBack: Sendable {
    /// The wallet backup keeps nothing of this wallet's app.
    struct NoBackup: Error {}

    /// The other phone's backup: the newest one, as a wallet that stands still takes none.
    var newestBackup: @Sendable () async throws -> PaykitStoreBackup.Store
    /// Closes the wallet, and runs the rest before anything opens it again.
    var closeWallet: @Sendable (_ then: @escaping @Sendable () async throws -> Void) async throws -> Void
    /// Whether the wallet is still the one the backup was read for. Asked once it is closed.
    var mayRestore: @Sendable () async -> Bool
    /// Forgets the contacts' payment lists, as they have the other phone's by now. Again, as the feed of a wallet that stands
    /// still may not have come to it yet.
    var forgetLists: @Sendable () async -> Void
    /// Restores the backup over the closed wallet's store, which keeps what only this phone holds.
    var restore: @Sendable (PaykitStoreBackup.Store) async throws -> Void
    /// Answers with what kept the wallet closed.
    var openWallet: @Sendable () async -> Error?

    /// On an error the wallet stands still as before, and the user can try again.
    func run() async throws {
        let backup = try await newestBackup()
        let restored: Result<Void, Error>
        do {
            try await closeWallet {
                guard await mayRestore() else { throw PaykitRequestsError.walletUnavailable }
                await forgetLists()
                try await restore(backup)
            }
            restored = .success(())
        } catch {
            restored = .failure(error)
        }
        // Also after a failure, so what the wallet holds is readable again.
        let failure = await openWallet()
        try restored.get()
        if let failure {
            throw failure
        }
    }
}
