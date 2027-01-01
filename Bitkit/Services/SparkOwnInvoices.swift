import Foundation

/// The Spark invoices this wallet made, by payment hash with their expiry in seconds since 1970, kept across launches so
/// the wallet never pays itself.
struct SparkOwnInvoices {
    static let key = "sparkOwnInvoices"
    static let limit = 2000
    private static let lock = NSLock()

    let store: UserDefaults

    /// Drops the expired ones, which nobody can pay, and past the limit the ones that expire first.
    func add(paymentHash: String, expiresAt: Int, now: Int) {
        Self.lock.withLock {
            var invoices = (read() ?? [:]).filter { $0.value > now }
            invoices[paymentHash.lowercased()] = expiresAt
            if invoices.count > Self.limit {
                Logger.warn("Dropped '\(invoices.count - Self.limit)' unexpired own Spark invoices", context: "SparkOwnInvoices")
                invoices = Dictionary(uniqueKeysWithValues: invoices.sorted { $0.value > $1.value }.prefix(Self.limit).map { ($0.key, $0.value) })
            }
            store.set(invoices, forKey: Self.key)
        }
    }

    /// Whether the wallet made the unexpired invoice, nil when the list can't be read.
    func contains(paymentHash: String, now: Int) -> Bool? {
        Self.lock.withLock {
            read().map { invoices in invoices[paymentHash.lowercased()].map { $0 > now } ?? false }
        }
    }

    func clear() {
        Self.lock.withLock { store.removeObject(forKey: Self.key) }
    }

    /// Nil when what is stored isn't such a list.
    private func read() -> [String: Int]? {
        guard let stored = store.object(forKey: Self.key) else { return [:] }
        return stored as? [String: Int]
    }
}
