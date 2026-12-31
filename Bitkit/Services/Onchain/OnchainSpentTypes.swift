import BitkitCore
import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// The address types whose coins the wallet's unconfirmed payments spend. Such a coin comes back when the network drops
/// the payment, and only a type that is looked at shows it.
struct OnchainSpentTypes: Equatable {
    /// Of every payment, whatever became of it.
    var inUse: Set<AddressType> = []
    /// Of the dropped ones and of an open attempt without a record, whose coins the wallet counts as its own again.
    var returned: Set<AddressType> = []
    /// False when a coin or its type is not known.
    var isComplete = true

    /// Why the type has to stay on, nil when no payment spends a coin of it.
    func refusal(of type: AddressType) -> Error? {
        if inUse.contains(type) {
            return AddressTypeInUse()
        }
        return isComplete ? nil : AddressTypeUnverified()
    }

    /// The attempt is read before the records: a payment that is accepted in between has its record by then.
    static func read(
        attempt: () async throws -> OnchainSendAttempt?, entries: () async throws -> [OnchainBroadcastEntry],
        details: (_ txid: String) async -> BitkitCore.TransactionDetails?
    ) async throws -> OnchainSpentTypes {
        let attempt = try await attempt().flatMap { $0.status.blocksNewSend ? $0 : nil }
        let entries = try await entries()
        var spent = OnchainSpentTypes()

        for entry in entries {
            let coins = await details(entry.txid)?.inputs.map { OnchainOutpoint(txid: $0.txid, vout: $0.vout) } ?? []
            await spent.add(coins, isReturned: entry.state == .dropped, details: details)
        }
        if let attempt {
            let hasEntry = entries.contains { attempt.containsCandidate($0.txid) }
            await spent.add(attempt.recoveryContext?.inputs ?? [], isReturned: !hasEntry, details: details)
        }
        return spent
    }

    private mutating func add(
        _ coins: [OnchainOutpoint], isReturned: Bool, details: (_ txid: String) async -> BitkitCore.TransactionDetails?
    ) async {
        if coins.isEmpty {
            isComplete = false
        }
        for coin in coins {
            let address = await details(coin.txid)?.outputs.first { $0.n == coin.vout }?.scriptpubkeyAddress
            guard let address, let type = AddressType.allAddressTypes.first(where: { $0.matchesAddressFormat(address, network: Env.network) })
            else {
                isComplete = false
                continue
            }
            inUse.insert(type)
            if isReturned {
                returned.insert(type)
            }
        }
    }
}
