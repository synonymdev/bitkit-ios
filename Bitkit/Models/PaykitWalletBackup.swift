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
        parts[Part.sentRequests]?.object?[identity.hex]?.object ?? [:]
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
    /// one saved later stays. USDT contacts and sent requests are added entry by entry and field by field, and a part this
    /// version doesn't know as a whole.
    mutating func add(_ other: PaykitWalletBackup) {
        for (name, theirs) in other.parts where theirs != .null {
            let own = parts[name] ?? .null
            parts[name] = switch (name, own, theirs) {
            case let (Part.signerIds, .object(own), .object(theirs)):
                .object(own.merging(theirs) { Self.savedAt($1) > Self.savedAt($0) ? $1 : $0 })
            case let (Part.receipts, .array(own), .array(theirs)):
                .array(own + theirs.filter { [here = Set(own)] in !here.contains($0) })
            case (Part.usdtContacts, _, _), (Part.sentRequests, _, _):
                own.addingMissing(from: theirs)
            default:
                own == .null ? theirs : own
            }
        }
    }
}

/// Keeps `paykitWallet` on this device for the next wallet backup, in the keychain, which a wipe clears.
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
    func update(_ change: (inout PaykitWalletBackup) -> Void) throws {
        let isChanged = try Self.lock.withLock {
            let saved = try current()
            var backup = saved
            change(&backup)
            guard backup != saved else { return false }
            try save(JSONEncoder().encode(backup))
            return true
        }
        if isChanged {
            Self.recordsChanged()
        }
    }
}
