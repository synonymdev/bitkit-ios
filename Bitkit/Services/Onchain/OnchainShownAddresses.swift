import Foundation

/// A received payment on record that paid an address. `isSeen`: the user was told about it, or never will be.
struct OnchainPaidActivity: Equatable, Sendable {
    var txid: String
    var sats: UInt64
    var isSeen: Bool
}

/// What the receive screen told the user about money at an address that the wallet did not list yet.
struct OnchainToldReceipt: Codable, Equatable {
    var address: String
    /// All that the screen told about `address`. What the wallet announced itself is not in it.
    var sats: UInt64 = 0
    /// What each payment the wallet listed took off `sats`, by txid, 0 for one that was known without the screen. The
    /// first answer for a payment stays: an event that is read again takes nothing twice, and nothing of what the
    /// screen told about another payment.
    var taken: [String: UInt64] = [:]

    /// What the screen told that no listed payment has taken yet.
    private var waiting: UInt64 {
        let used = taken.values.reduce(0, +)
        return sats - min(sats, used)
    }

    /// The part of `payment` the screen told.
    mutating func take(_ payment: OnchainPaidActivity) -> UInt64 {
        if let before = taken[payment.txid] {
            return before
        }
        let part = payment.isSeen ? 0 : min(payment.sats, waiting)
        taken[payment.txid] = part
        return part
    }

    /// Tells all that is new of the `atAddress` sats, which is what no payment in `listed` paid and the screen did not
    /// tell, and returns it. Nothing changes when nothing is new.
    mutating func tell(_ atAddress: UInt64, listed: [OnchainPaidActivity]) -> UInt64 {
        var settled = self
        for payment in listed {
            _ = settled.take(payment)
        }
        let known = listed.reduce(settled.waiting) { $0 + $1.sats }
        guard atAddress > known else { return 0 }
        settled.sats += atAddress - known
        self = settled
        return atAddress - known
    }
}

/// The addresses the user may have given to a payer, as the event pump needs them.
struct OnchainShown: Equatable {
    /// The receive address the app has saved.
    var savedAddress: String?
    /// The one the receive screen showed last. The app may have saved another since.
    var lastShownAddress: String?
    /// By address, the last told one last.
    var told: [OnchainToldReceipt] = []

    var addresses: Set<String> {
        Set((told.map(\.address) + [savedAddress, lastShownAddress].compactMap { $0 }).filter { !$0.isEmpty })
    }
}

/// Keeps what the receive screen showed and what it told, so that a payment to a shown address that a scan finds is
/// announced, and one that was told already is not announced again. A wipe clears it with the other user defaults.
final class OnchainShownAddresses: @unchecked Sendable {
    static let shared = OnchainShownAddresses()

    private static let savedAddressKey = "onchainAddress"
    private static let lastShownKey = "onchainLastShownAddress"
    private static let toldKey = "onchainToldReceipts"

    /// The app moves on to a new address after each payment, so an older receipt waits for nothing any more.
    static let maxReceipts = 20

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

    /// The user was told about money at `address`, so it is not shown for another payment.
    func isTold(_ address: String) -> Bool {
        lock.withLock { told().contains { $0.address == address } }
    }

    /// Stores that the user is told now about the `sats` at `address`, and returns the part that is new to them, see
    /// `OnchainToldReceipt.tell`. Only for the pump, in its turn: `listed` must not change before this is stored.
    func tell(address: String, sats: UInt64, listed: [OnchainPaidActivity]) -> UInt64 {
        lock.withLock {
            var receipts = told()
            var receipt = receipts.first { $0.address == address } ?? OnchainToldReceipt(address: address)
            let part = receipt.tell(sats, listed: listed)
            guard part > 0 else { return 0 }
            receipts.removeAll { $0.address == address }
            // When it is not stored the payment is announced once the wallet lists it
            return save((receipts + [receipt]).suffix(Self.maxReceipts)) ? part : 0
        }
    }

    /// Takes a payment off what was told and returns how much of it was told. `paid` has what it pays to each address,
    /// by address.
    func takeTold(_ paid: [String: OnchainPaidActivity]) -> UInt64 {
        lock.withLock {
            let before = told()
            var receipts = before
            var known: UInt64 = 0
            for index in receipts.indices {
                guard let payment = paid[receipts[index].address] else { continue }
                known += receipts[index].take(payment)
            }
            if receipts != before {
                save(receipts)
            }
            return known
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

    private func told() -> [OnchainToldReceipt] {
        defaults.data(forKey: Self.toldKey).flatMap { try? JSONDecoder().decode([OnchainToldReceipt].self, from: $0) } ?? []
    }

    @discardableResult
    private func save(_ receipts: [OnchainToldReceipt]) -> Bool {
        do {
            try defaults.set(JSONEncoder().encode(receipts), forKey: Self.toldKey)
            return true
        } catch {
            Logger.error("Failed to store what was told of a payment: \(error)", context: "OnchainShownAddresses")
            return false
        }
    }
}
