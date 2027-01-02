import Foundation

/// Work that still writes something once its call to the wallet returned, so a close waits for it.
final class PaykitPendingWork: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T>(_ body: () async throws -> T) async rethrows -> T {
        lock.withLock { count += 1 }
        defer {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                count -= 1
                guard count == 0 else { return [] }
                defer { self.waiters = [] }
                return self.waiters
            }
            waiters.forEach { $0.resume() }
        }
        return try await body()
    }

    /// Returns once none is under way.
    func settled() async {
        await withCheckedContinuation { (settled: CheckedContinuation<Void, Never>) in
            let isIdle = lock.withLock {
                guard count > 0 else { return true }
                waiters.append(settled)
                return false
            }
            if isIdle {
                settled.resume()
            }
        }
    }
}
