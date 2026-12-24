import Foundation

/// Admits the wallet work a wipe must not run over: storing received payments and restoring a wallet. A wipe closes the
/// admission first, so nothing new starts, what already runs names no contact and completes no restore, and the wipe waits for
/// its last writes before it deletes anything.
final class WalletOperationAdmission: @unchecked Sendable {
    /// The wallet the work was for is being wiped.
    struct WalletWipingError: Error {}

    static let shared = WalletOperationAdmission()

    private let lock = NSLock()
    private var isWiping = false
    /// The work under way: false once it was cancelled or a wipe overtook it.
    private var operations: [UUID: Bool] = [:]
    private var drains: [CheckedContinuation<Void, Never>] = []

    /// Stores received payments. The contact of one belongs to this wallet's history, so `operation` asks right before each
    /// write whether it may still name it.
    func withReceiptAttribution(_ operation: (@escaping @Sendable () -> Bool) async throws -> Void) async throws {
        try await withOperation(operation)
    }

    /// Restores a wallet; throws when a wipe overtook it, whatever `operation` returned.
    func withWalletRestore<T>(_ operation: () async throws -> T) async throws -> T {
        try await withOperation { isCurrent in
            let result = try await operation()
            try Task.checkCancellation()
            guard isCurrent() else { throw WalletWipingError() }
            return result
        }
    }

    private func withOperation<T>(_ operation: (@escaping @Sendable () -> Bool) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let id = UUID()
        try lock.withLock {
            guard !isWiping else { throw WalletWipingError() }
            operations[id] = true
        }
        defer { end(id) }
        return try await withTaskCancellationHandler {
            try await operation { self.lock.withLock { self.operations[id] == true } }
        } onCancel: {
            lock.withLock {
                if operations[id] != nil {
                    operations[id] = false
                }
            }
        }
    }

    private func end(_ id: UUID) {
        let drained: [CheckedContinuation<Void, Never>] = lock.withLock {
            operations[id] = nil
            guard operations.isEmpty else { return [] }
            defer { drains = [] }
            return drains
        }
        drained.forEach { $0.resume() }
    }

    // MARK: - Wallet wipe

    var isWalletWiping: Bool {
        lock.withLock { isWiping }
    }

    /// Refuses new work and overtakes what runs. A failed attempt leaves it so for the next one.
    func beginWipe() {
        lock.withLock {
            isWiping = true
            operations = operations.mapValues { _ in false }
        }
    }

    /// Returns once nothing admitted before the wipe still runs.
    func drain() async {
        await withCheckedContinuation { continuation in
            let isDrained = lock.withLock {
                guard !operations.isEmpty else { return true }
                drains.append(continuation)
                return false
            }
            if isDrained {
                continuation.resume()
            }
        }
    }

    /// Admits work again, for the wallet that comes after the wiped one.
    func endWipe() {
        lock.withLock { isWiping = false }
    }
}
