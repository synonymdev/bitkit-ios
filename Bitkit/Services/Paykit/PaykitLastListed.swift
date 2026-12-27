import Foundation

/// What a wallet last listed of one kind of record. A list can lack records the wallet holds, as while one waits for its key. One it
/// listed before stays as it was then, until it is listed again or the list is whole.
struct PaykitLastListed<ID: Hashable, Record> {
    private let id: (Record) -> ID
    private var records: [Record] = []
    /// The ones listed before that the last list lacks.
    private(set) var lacked: Set<ID> = []
    /// When the read of the last complete list with each of them began.
    private(set) var readAt: [ID: Date] = [:]
    private weak var wallet: AnyObject?

    init(id: @escaping (Record) -> ID) {
        self.id = id
    }

    /// The `entries` a list of `wallet` holds, whose read began at `date`, with those listed before in place of what it lacks.
    mutating func records(
        _ entries: [Record], isWhole: Bool, isComplete: Bool = true, of wallet: AnyObject, at date: Date = Date(), now: Date = Date()
    ) -> [Record] {
        let listed = Set(entries.map(id))
        if !isWhole, self.wallet === wallet {
            let kept = records.filter { !listed.contains(id($0)) }
            records = entries + kept
            lacked = Set(kept.map(id))
        } else {
            records = entries
            lacked = []
            readAt = [:]
        }
        // A read later than now was by a clock that was ahead, so nothing tells whether a deadline had passed by then.
        readAt = readAt.filter { $0.value <= now }
        if isComplete {
            readAt.merge(listed.map { ($0, date) }) { _, new in new }
        }
        self.wallet = wallet
        return records
    }

    /// The record `id` as `wallet` last listed it, nil when it didn't.
    func record(_ id: ID, of wallet: AnyObject) -> Record? {
        self.wallet === wallet ? records.first { self.id($0) == id } : nil
    }
}
