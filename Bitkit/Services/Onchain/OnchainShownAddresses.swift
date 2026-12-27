import Foundation

/// A payment the receive screen told the user about from the money it saw at the address, before any event of it.
struct OnchainToldReceipt: Codable, Equatable {
    var address: String
    /// All that was at the address when the user was told.
    var sats: UInt64
    /// What each transaction took off `sats`, by txid. A transaction whose event is read again gets the same part.
    var taken: [String: UInt64] = [:]
}

/// The addresses the user may have given to a payer, as the event pump needs them.
struct OnchainShown: Equatable {
    /// The receive address the app has saved.
    var savedAddress: String?
    /// The one the receive screen showed last. The app may have saved another since.
    var lastShownAddress: String?
    var told: OnchainToldReceipt?

    var addresses: Set<String> {
        Set([savedAddress, lastShownAddress, told?.address].compactMap { $0 }.filter { !$0.isEmpty })
    }
}

/// Keeps what the receive screen showed and what it told, so that a payment to a shown address that a scan finds is
/// announced, and one that was told already is not announced again. A wipe clears it with the other user defaults.
final class OnchainShownAddresses: @unchecked Sendable {
    static let shared = OnchainShownAddresses()

    private static let savedAddressKey = "onchainAddress"
    private static let lastShownKey = "onchainLastShownAddress"
    private static let toldKey = "onchainToldReceipt"

    private let defaults: UserDefaults
    /// Held for a read and the write that follows from it.
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func shown() -> OnchainShown {
        lock.withLock {
            OnchainShown(
                savedAddress: defaults.string(forKey: Self.savedAddressKey),
                lastShownAddress: defaults.string(forKey: Self.lastShownKey),
                told: told()
            )
        }
    }

    func setLastShown(_ address: String) {
        lock.withLock { defaults.set(address, forKey: Self.lastShownKey) }
    }

    /// `sats` is all that is at the address. Called before the user is told. What was told of an address never gets
    /// less, and what transactions took off it stays.
    func setTold(address: String, sats: UInt64) {
        lock.withLock {
            var receipt = told().flatMap { $0.address == address ? $0 : nil } ?? OnchainToldReceipt(address: address, sats: 0)
            receipt.sats = max(receipt.sats, sats)
            save(receipt)
        }
    }

    /// How much of what `txid` pays to `address` the user was told already. The same at every call for a transaction.
    func takeTold(address: String, txid: String, paidSats: UInt64) -> UInt64 {
        lock.withLock {
            guard var receipt = told(), receipt.address == address else { return 0 }
            if let before = receipt.taken[txid] {
                return before
            }
            // No underflow: each part is at most what was left
            let part = min(paidSats, receipt.sats - receipt.taken.values.reduce(0, +))
            guard part > 0 else { return 0 }
            receipt.taken[txid] = part
            save(receipt)
            return part
        }
    }

    /// For another wallet.
    func clear() {
        lock.withLock {
            defaults.set("", forKey: Self.savedAddressKey)
            defaults.removeObject(forKey: Self.lastShownKey)
            defaults.removeObject(forKey: Self.toldKey)
        }
    }

    private func told() -> OnchainToldReceipt? {
        defaults.data(forKey: Self.toldKey).flatMap { try? JSONDecoder().decode(OnchainToldReceipt.self, from: $0) }
    }

    private func save(_ receipt: OnchainToldReceipt) {
        do {
            try defaults.set(JSONEncoder().encode(receipt), forKey: Self.toldKey)
        } catch {
            Logger.error("Failed to store what was told of a payment: \(error)", context: "OnchainShownAddresses")
        }
    }
}
