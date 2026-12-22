import Combine
import Foundation

/// The wallet backup's `paykitWallet`: what a restored wallet needs to carry on with Paykit where it left off. Any part may be
/// missing, and one this version doesn't know is written back as it was read. Shared with bitkit-android, which spells the
/// parts the same way.
struct PaykitWalletBackup: Codable, Equatable {
    private enum Part {
        static let signerIds = "signerIds"
    }

    private(set) var parts: [String: JSONValue]

    init(parts: [String: JSONValue] = [:]) {
        self.parts = parts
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

    /// When a signer ID was saved, in Unix milliseconds; 0 for one saved without its time.
    private static func savedAt(_ signerId: JSONValue) -> Int64 {
        if signerId == .null {
            return -1
        }
        guard case let .int(time) = signerId.object?["at"] else { return 0 }
        return time
    }

    /// Takes the parts of `other` that are missing here; what is here already stays. Signer IDs are compared identity by
    /// identity, and the one saved later stays.
    mutating func add(_ other: PaykitWalletBackup) {
        for (name, theirs) in other.parts where theirs != .null {
            let own = parts[name] ?? .null
            parts[name] = switch (name, own, theirs) {
            case let (Part.signerIds, .object(own), .object(theirs)):
                .object(own.merging(theirs) { Self.savedAt($1) > Self.savedAt($0) ? $1 : $0 })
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
            Self.changedSubject.send()
        }
    }
}
