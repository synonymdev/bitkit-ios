import Foundation

/// What a wallet last listed of one kind of record. A list leaves out the records the wallet holds and can't read for now, as
/// while one waits for its key. One it listed before stays as it was then, until it is listed again or the list is whole.
struct PaykitLastListed<ID: Hashable, Record> {
    private let id: (Record) -> ID
    private var records: [Record] = []
    private weak var wallet: AnyObject?

    init(id: @escaping (Record) -> ID) {
        self.id = id
    }

    /// The `entries` a list of `wallet` holds, with those listed before in place of the `leftOut` ones.
    mutating func records(_ entries: [Record], leftOut: UInt64, of wallet: AnyObject) -> [Record] {
        if leftOut > 0, self.wallet === wallet {
            let listed = Set(entries.map(id))
            records = entries + records.filter { !listed.contains(id($0)) }
        } else {
            records = entries
        }
        self.wallet = wallet
        return records
    }

    /// The record `id` as `wallet` last listed it, nil when it didn't.
    func record(_ id: ID, of wallet: AnyObject) -> Record? {
        self.wallet === wallet ? records.first { self.id($0) == id } : nil
    }
}
