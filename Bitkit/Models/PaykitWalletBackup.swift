import Combine
import Foundation

/// The wallet backup's `paykitWallet`: what a restored wallet needs to carry on with Paykit where it left off. Any part may be
/// missing, and one this version doesn't know is written back as it was read. Shared with bitkit-android, which spells the
/// parts the same way.
struct PaykitWalletBackup: Codable, Equatable {
    private enum Part {
        static let signerIds = "signerIds"
        static let usdtContacts = "usdtContacts"
        static let receipts = "receipts"
        static let sentRequests = "sentRequests"
        static let allowances = "allowances"
        static let subscriptions = "subscriptions"
        static let legacyImport = "legacyImport"
        static let locksReaders = "locksReaders"
    }

    private(set) var parts: [String: JSONValue]

    init(parts: [String: JSONValue] = [:]) {
        self.parts = parts
    }

    /// The parts that hold something, with the requests `identity` sent by their IDs.
    init(usdtContacts: [String: [String: String]], receipts: [String], sentRequests: [String: JSONValue], identity: Data?) {
        parts = [:]
        if !usdtContacts.isEmpty {
            parts[Part.usdtContacts] = .object(usdtContacts.mapValues { .object($0.mapValues { .string($0) }) })
        }
        if !receipts.isEmpty {
            parts[Part.receipts] = .array(receipts.map { .string($0) })
        }
        if let identity, !sentRequests.isEmpty {
            parts[Part.sentRequests] = .object([identity.hex: .object(sentRequests)])
        }
    }

    init(from decoder: Decoder) throws {
        parts = try decoder.singleValueContainer().decode([String: JSONValue].self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(parts)
    }

    var isEmpty: Bool {
        parts.isEmpty
    }

    /// Which signer of `identity` this wallet is, nil when nothing tells. A restored wallet carries on as that signer by it.
    func signerId(of identity: Data) -> Data? {
        let saved = signerIds[identity.hex]
        return (saved?.object?["id"] ?? saved)?.string?.hexaData
    }

    /// Saves a new signer ID with the time, by which a merge tells which of two phones signs now.
    mutating func setSignerId(_ signerId: Data, of identity: Data, at now: Date = Date()) {
        guard signerId != self.signerId(of: identity) else { return }
        // Later than the one it replaces, also when that one came from a phone whose clock is ahead.
        let savedAt = max(Int64(now.timeIntervalSince1970 * 1000), Self.savedAt(signerIds[identity.hex] ?? .null) &+ 1)
        var signerIds = signerIds
        signerIds[identity.hex] = .object(["id": .string(signerId.hex), "at": .int(savedAt)])
        parts[Part.signerIds] = .object(signerIds)
    }

    /// This wallet's signer ID for each identity it opened, by the identity's public key, both in lowercase hex.
    private var signerIds: [String: JSONValue] {
        parts[Part.signerIds]?.object ?? [:]
    }

    /// Whether `other` has the same signer ID for every identity.
    func hasSignerIds(of other: PaykitWalletBackup) -> Bool {
        signerIds == other.signerIds
    }

    /// The public key of the contact each USDT transfer went to or came from, by the identity's public key in lowercase hex and
    /// the transfer ID.
    var usdtContacts: [String: [String: String]] {
        (parts[Part.usdtContacts]?.object ?? [:]).compactMapValues { $0.object?.compactMapValues(\.string) }
    }

    /// The received payments whose receipt was sent, by payment hash, transaction ID or USDT transfer ID.
    var receipts: [String] {
        (parts[Part.receipts]?.array ?? []).compactMap(\.string)
    }

    /// The requests `identity` sent, by their IDs.
    func sentRequests(of identity: Data) -> [String: JSONValue] {
        entries(Part.sentRequests, of: identity)
    }

    /// The dollar limits the user picked for each Allowance `identity` set, by its record.
    func allowanceLimits(of identity: Data) -> [String: PaykitAllowanceLimits] {
        entries(Part.allowances, of: identity).compactMapValues { $0.object?["limits"].flatMap(PaykitAllowanceLimits.init) }
    }

    mutating func setAllowanceLimits(_ limits: PaykitAllowanceLimits, record: String, of identity: Data) {
        add(limits.json, as: "limits", to: record, in: Part.allowances, of: identity)
    }

    /// The Allowances `identity` was asked for whose review opened by itself, by record: each does once.
    func presentedAllowances(of identity: Data) -> Set<String> {
        presented(Part.allowances, of: identity)
    }

    mutating func setAllowancePresented(record: String, of identity: Data) {
        add(.bool(true), as: "presented", to: record, in: Part.allowances, of: identity)
    }

    /// The subscriptions a contact proposed to `identity` whose review opened by itself, by `RequestId.key`: each does once.
    func presentedSubscriptions(of identity: Data) -> Set<String> {
        presented(Part.subscriptions, of: identity)
    }

    mutating func setSubscriptionPresented(request: String, of identity: Data) {
        add(.bool(true), as: "presented", to: request, in: Part.subscriptions, of: identity)
    }

    /// The starts of the due Billing Periods `identity` dismissed, in Unix milliseconds, by the subscription's `RequestId.key`.
    func dismissedPeriods(of identity: Data) -> [String: Set<UInt64>] {
        entries(Part.subscriptions, of: identity).compactMapValues { $0.object?["dismissed"]?.object.map { Set($0.keys.compactMap(UInt64.init)) } }
    }

    mutating func dismissPeriod(startingAt start: UInt64, request: String, of identity: Data) {
        add(.object([String(start): .bool(true)]), as: "dismissed", to: request, in: Part.subscriptions, of: identity)
    }

    private func presented(_ part: String, of identity: Data) -> Set<String> {
        Set(entries(part, of: identity).filter { $0.value.object?["presented"] == .bool(true) }.keys)
    }

    private func entries(_ part: String, of identity: Data) -> [String: JSONValue] {
        parts[part]?.object?[identity.hex]?.object ?? [:]
    }

    /// Adds as a merge does: what the user chose for an Allowance or a subscription is never taken back.
    private mutating func add(_ value: JSONValue, as field: String, to entry: String, in part: String, of identity: Data) {
        parts[part] = (parts[part] ?? .null).addingMissing(from: .object([identity.hex: .object([entry: .object([field: value])])]))
    }

    /// What was taken over from Bitkit 3.2, for each identity by its public key in lowercase hex.
    private func legacyImport(of identity: Data) -> [String: JSONValue] {
        parts[Part.legacyImport]?.object?[identity.hex]?.object ?? [:]
    }

    /// The contacts taken over from Bitkit 3.2 with the names they had there, empty for one without a name. Whom the user
    /// added since is none of them.
    func legacyContactNames(of identity: Data) -> [String: String] {
        let added = legacyAdded(of: identity)
        return legacyNames(of: identity).filter { added[$0.key] == nil }.compactMapValues(\.string)
    }

    private func legacyNames(of identity: Data) -> [String: JSONValue] {
        legacyImport(of: identity)["names"]?.object ?? [:]
    }

    /// Everything Bitkit 3.2 left was taken over, which happens once.
    func isLegacyImportDone(of identity: Data) -> Bool {
        legacyImport(of: identity)["done"] == .bool(true)
    }

    /// Adds contacts taken over, keeping the names already here, and drops the blocked, whom the import no longer saves.
    mutating func addLegacyContacts(_ names: [String: String], except blocked: Set<String>, of identity: Data) {
        let kept = Self.named(legacyNames(of: identity), names.mapValues { .string($0) }).filter { !blocked.contains($0.key) }
        setLegacyImport("names", to: kept.isEmpty ? nil : .object(kept), of: identity)
    }

    /// The names of both: one replaces only a missing one.
    private static func named(_ here: [String: JSONValue], _ new: [String: JSONValue]) -> [String: JSONValue] {
        here.merging(new) { $0.string?.isEmpty == false ? $0 : $1 }
    }

    /// Notes that the user added `contacts` since, whatever another phone's copy still says they were on Bitkit 3.2.
    mutating func setLegacyAdded(_ contacts: Set<String>, of identity: Data) {
        setLegacyAdded(legacyAdded(of: identity).merging(contacts.map { ($0, .bool(true)) }) { here, _ in here }, of: identity)
    }

    mutating func removeLegacyAdded(_ contacts: Set<String>, of identity: Data) {
        setLegacyAdded(legacyAdded(of: identity).filter { !contacts.contains($0.key) }, of: identity)
    }

    private func legacyAdded(of identity: Data) -> [String: JSONValue] {
        legacyImport(of: identity)["added"]?.object ?? [:]
    }

    private mutating func setLegacyAdded(_ added: [String: JSONValue], of identity: Data) {
        setLegacyImport("added", to: added.isEmpty ? nil : .object(added), of: identity)
    }

    /// When a first try found something Bitkit 3.2 kept for `identity` unreadable, saved in Unix milliseconds.
    func legacyImportWaitingSince(of identity: Data) -> Date? {
        guard case let .int(time) = legacyImport(of: identity)["waitingSince"] else { return nil }
        return Date(timeIntervalSince1970: Double(time) / 1000)
    }

    mutating func setLegacyImportWaiting(since now: Date, of identity: Data) {
        guard legacyImport(of: identity)["waitingSince"] == nil else { return }
        setLegacyImport("waitingSince", to: .int(Int64(now.timeIntervalSince1970 * 1000)), of: identity)
    }

    /// What the homeserver held when it was last read, which is newer than the wallet backup's copy. Nil if it never was, and
    /// once the import is done.
    func legacyState(of identity: Data) -> LegacyPaykitImportState? {
        legacyImport(of: identity)["state"]?.string.flatMap { try? JSONDecoder().decode(LegacyPaykitImportState.self, from: Data($0.utf8)) }
    }

    /// Saves `state` as one string, so adding another phone's backup never mixes two states.
    mutating func setLegacyState(_ state: LegacyPaykitImportState, of identity: Data) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try setLegacyImport("state", to: .string(String(decoding: encoder.encode(state), as: UTF8.self)), of: identity)
    }

    /// The receipts sent on Bitkit 3.2 whose payment wasn't found yet, each with its `LegacyPaykitPayment.occasionKey` by its
    /// ID.
    func legacyReceipts(of identity: Data) -> [String: String] {
        (legacyImport(of: identity)["receipts"]?.object?["occasions"]?.object ?? [:]).compactMapValues(\.string)
    }

    /// When their payments were first looked for. Nil before that, and when none is left.
    func legacyReceiptsSince(of identity: Data) -> Date? {
        guard case let .int(time) = legacyImport(of: identity)["receipts"]?.object?["since"] else { return nil }
        return Date(timeIntervalSince1970: Double(time) / 1000)
    }

    /// Adds `receipts` to those to look for.
    mutating func addLegacyReceipts(_ receipts: [String: String], of identity: Data) {
        setLegacyReceipts(legacyReceipts(of: identity).merging(receipts) { $1 }, since: legacyReceiptsSince(of: identity), of: identity)
    }

    /// Ends a look for the receipts at `now` that is through with `ids`. The time of the first look is what counts.
    mutating func endLookForLegacyReceipts(without ids: Set<String>, at now: Date, of identity: Data) {
        let left = legacyReceipts(of: identity).filter { !ids.contains($0.key) }
        setLegacyReceipts(left, since: legacyReceiptsSince(of: identity) ?? now, of: identity)
    }

    private mutating func setLegacyReceipts(_ receipts: [String: String], since: Date?, of identity: Data) {
        var fields: [String: JSONValue] = ["occasions": .object(receipts.mapValues { .string($0) })]
        fields["since"] = since.map { .int(Int64(($0.timeIntervalSince1970 * 1000).rounded())) }
        setLegacyImport("receipts", to: receipts.isEmpty ? nil : .object(fields), of: identity)
    }

    /// The payments made and received on Bitkit 3.2, but for failed ones and one this version doesn't know. Two copies of the old
    /// state can have one payment under two IDs: of two paid ones the earlier one counts, and a paid one over a pending one.
    func legacyPayments(of identity: Data) -> [LegacyPaykitPayment] {
        let payments = (legacyImport(of: identity)["rows"]?.object ?? [:]).compactMap { LegacyPaykitPayment(id: $0.key, json: $0.value) }
            .filter { $0.kind != .failed }
            .sorted { ($0.at, $0.id) < ($1.at, $1.id) }
        let paid = Set(payments.filter { $0.kind == .paid }.map { [$0.contact, $0.paidFor] })
        var listed = Set<[String]>()
        return payments.filter {
            guard !$0.paidFor.isEmpty else { return true }
            let occasion = [$0.contact, $0.paidFor]
            return $0.kind == .paid ? listed.insert(occasion).inserted : !paid.contains(occasion)
        }
    }

    /// Adds payments taken over, each in place of one with its ID that knows less, as a later run can read a newer state.
    mutating func addLegacyPayments(_ payments: [LegacyPaykitPayment], of identity: Data) {
        let new = Dictionary(payments.map { ($0.id, $0.json) }) { first, _ in first }
        let all = Self.settled(legacyImport(of: identity)["rows"]?.object ?? [:], new)
        setLegacyImport("rows", to: all.isEmpty ? nil : .object(all), of: identity)
    }

    /// The payments of both: one that ended is never pending again, whoever still says so.
    private static func settled(_ here: [String: JSONValue], _ new: [String: JSONValue]) -> [String: JSONValue] {
        here.merging(new) { certainty(of: $0) < certainty(of: $1) ? $1 : $0 }
    }

    /// How much a payment's row tells of how it ended. One that went through counts over one that failed, and so does a kind
    /// this version doesn't know.
    private static func certainty(of payment: JSONValue) -> Int {
        switch payment.object?["kind"]?.string {
        case LegacyPaykitPayment.Kind.pending.rawValue: 0
        case LegacyPaykitPayment.Kind.failed.rawValue: 1
        default: 2
        }
    }

    /// `imports` of Bitkit 3.2 with each name and payment as `other` has it where that knows more.
    private static func completing(_ imports: JSONValue, from other: JSONValue) -> JSONValue {
        guard let all = imports.object, let others = other.object else { return imports }
        return .object(all.merging(others) { here, theirs in
            guard var fields = here.object else { return here }
            for (field, join) in [("names", named), ("rows", settled)] {
                guard let own = fields[field]?.object, let added = theirs.object?[field]?.object else { continue }
                fields[field] = .object(join(own, added))
            }
            return .object(fields)
        })
    }

    /// The user was told that the update ended their subscriptions and allowances.
    func isLegacyNoticeShown(of identity: Data) -> Bool {
        legacyImport(of: identity)["notice"] == .bool(true)
    }

    mutating func setLegacyNoticeShown(of identity: Data) {
        setLegacyImport("notice", to: .bool(true), of: identity)
    }

    mutating func setLegacyImportDone(of identity: Data) {
        setLegacyImport("done", to: .bool(true), of: identity)
        setLegacyImport("state", to: nil, of: identity)
    }

    private mutating func setLegacyImport(_ field: String, to value: JSONValue?, of identity: Data) {
        var imports = parts[Part.legacyImport]?.object ?? [:]
        var fields = legacyImport(of: identity)
        fields[field] = value
        imports[identity.hex] = fields.isEmpty ? nil : .object(fields)
        parts[Part.legacyImport] = imports.isEmpty ? nil : .object(imports)
    }

    /// The readers of `seller`'s locked posts that were looked at once and never are again, by their public keys.
    func locksReaders(of seller: Data) -> Set<Data> {
        Set((parts[Part.locksReaders]?.object?[seller.hex]?.object ?? [:]).keys.map(\.hexaData))
    }

    mutating func addLocksReader(_ reader: Data, of seller: Data) {
        let added = JSONValue.object([seller.hex: .object([reader.hex: .bool(true)])])
        parts[Part.locksReaders] = (parts[Part.locksReaders] ?? .null).addingMissing(from: added)
    }

    /// Adds the sent requests of `other` to `requests`, field by field, but for what a receipt says of its delivery: that
    /// stays with its own receipt, and one of the two knowing it as sent is enough. A USDT transfer that the receipt's
    /// payments name wins over another one.
    private static func adding(sentRequests other: JSONValue, to requests: JSONValue) -> JSONValue {
        var (own, theirs) = (requests, other)
        for (identity, requests) in own.object ?? [:] {
            for (id, request) in requests.object ?? [:] {
                guard let here = request.object?["receipt"]?.object,
                      let there = theirs.object?[identity]?.object?[id]?.object?["receipt"]?.object
                else { continue }
                if there["msgId"] == here["msgId"], there["deliveryUnknown"] != .bool(true) {
                    own = own.setting([identity, id, "receipt", "deliveryUnknown"], to: nil)
                }
                theirs = theirs.setting([identity, id, "receipt", "deliveryUnknown"], to: nil)
            }
        }
        var added = ending(own, as: theirs).addingMissing(from: theirs)
        for (identity, all) in added.object ?? [:] {
            for (id, request) in all.object ?? [:] {
                let payments = request.object?["receipt"]?.object?["payments"]?.array ?? []
                let transfers = [requests, other].compactMap { $0.object?[identity]?.object?[id]?.object?["usdtReceived"] }
                if let named = transfers.first(where: { $0.object?["transfer"].map(payments.contains) == true }) {
                    added = added.setting([identity, id, "usdtReceived"], to: named)
                }
            }
        }
        return added
    }

    /// The sent `requests`, each paid or ended as `other` has it where only that knows so.
    private static func ending(_ requests: JSONValue, as other: JSONValue) -> JSONValue {
        guard let all = requests.object, let others = other.object else { return requests }
        return .object(all.merging(others) { here, theirs in
            guard let own = here.object, let added = theirs.object else { return here }
            return .object(own.merging(added) { own, theirs in
                guard let fields = own.object, let ended = theirs.object, !has("receipt", fields) else { return own }
                let isUnanswered = ["sending", "requested"].contains(fields["status"]?.string)
                let known: [String] = if isPaid(fields) {
                    // Only the receipt says for sure which transfer paid it.
                    has("receipt", ended) ? ["usdtReceived"] : []
                } else if isPaid(ended) {
                    ["status", "paidAt", "paidWith", "usdtReceived"]
                } else if isUnanswered, ["failed", "cancelled"].contains(ended["status"]?.string) {
                    ["status"]
                } else {
                    []
                }
                return .object(fields.merging(ended.filter { known.contains($0.key) }) { $1 })
            })
        })
    }

    /// The status alone doesn't say so: a payment without a proof is kept beside it.
    private static func isPaid(_ request: [String: JSONValue]) -> Bool {
        request["status"]?.string == "paid" || has("paidAt", request) || has("receipt", request)
    }

    private static func has(_ field: String, _ request: [String: JSONValue]) -> Bool {
        request[field] ?? .null != .null
    }

    /// When a signer ID was saved, in Unix milliseconds; 0 for one saved without its time.
    private static func savedAt(_ signerId: JSONValue) -> Int64 {
        if signerId == .null {
            return -1
        }
        guard case let .int(time) = signerId.object?["at"] else { return 0 }
        return time
    }

    /// Adds what `other` has and this lacks; what is here already stays. Signer IDs are compared identity by identity, and the
    /// one saved later stays. USDT contacts, sent requests, what the user chose for Allowances and subscriptions, Locks readers
    /// and what was taken over from Bitkit 3.2 are added entry by entry and field by field, where a request is paid or ended as
    /// the one that knows so says, a payment ends as the one that knows more of it says and a name replaces a missing one, and a
    /// part this version doesn't know as a whole.
    mutating func add(_ other: PaykitWalletBackup) {
        for (name, theirs) in other.parts where theirs != .null {
            let own = parts[name] ?? .null
            parts[name] = switch (name, own, theirs) {
            case let (Part.signerIds, .object(own), .object(theirs)):
                .object(own.merging(theirs) { Self.savedAt($1) > Self.savedAt($0) ? $1 : $0 })
            case let (Part.receipts, .array(own), .array(theirs)):
                .array(own + theirs.filter { [here = Set(own)] in !here.contains($0) })
            case (Part.sentRequests, _, _):
                Self.adding(sentRequests: theirs, to: own)
            case (Part.usdtContacts, _, _), (Part.allowances, _, _), (Part.subscriptions, _, _), (Part.locksReaders, _, _):
                own.addingMissing(from: theirs)
            case (Part.legacyImport, _, _):
                Self.completing(own.addingMissing(from: theirs), from: theirs)
            default:
                own == .null ? theirs : own
            }
        }
    }
}

private extension JSONValue {
    /// With `value` in the field at the end of `path`, without that field for nil. The fields that lead to it stay as they are.
    func setting(_ path: [String], to value: JSONValue?) -> JSONValue {
        guard var fields = object, let name = path.first else { return self }
        fields[name] = path.count == 1 ? value : fields[name]?.setting(Array(path.dropFirst()), to: value)
        return .object(fields)
    }
}

/// Keeps `paykitWallet` on this device for the next wallet backup, in the keychain, which a wipe clears. What the user chose
/// for Allowances and subscriptions is kept nowhere else.
struct PaykitWalletBackupStore: Sendable {
    var load: @Sendable () throws -> Data?
    var save: @Sendable (Data) throws -> Void

    static let keychain = PaykitWalletBackupStore(
        load: { try Keychain.load(key: .paykitWalletBackup) },
        save: { try Keychain.upsert(key: .paykitWalletBackup, data: $0) }
    )

    private static let lock = NSLock()
    private static let changedSubject = PassthroughSubject<Void, Never>()

    static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        changedSubject.eraseToAnyPublisher()
    }

    /// Asks for a wallet backup for a record that is kept elsewhere on this device.
    static func recordsChanged() {
        changedSubject.send()
    }

    func current() throws -> PaykitWalletBackup {
        try load().map { try JSONDecoder().decode(PaykitWalletBackup.self, from: $0) } ?? PaykitWalletBackup()
    }

    /// Saves, and asks for a wallet backup, only when `change` changes something.
    func update(_ change: (inout PaykitWalletBackup) throws -> Void) throws {
        let isChanged = try Self.lock.withLock {
            let saved = try current()
            var backup = saved
            try change(&backup)
            guard backup != saved else { return false }
            try save(JSONEncoder().encode(backup))
            return true
        }
        if isChanged {
            Self.recordsChanged()
        }
    }
}
