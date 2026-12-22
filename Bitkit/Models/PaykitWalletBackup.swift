import Combine
import Foundation

/// The wallet backup's `paykitWallet`: what a restored wallet needs to carry on with Paykit where it left off. Any part may be
/// missing, and one this version doesn't know is written back as it was read. Shared with bitkit-android, which spells the
/// parts the same way.
struct PaykitWalletBackup: Codable, Equatable {
    private static let signerIdsPart = "signerIds"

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
        signerIds[identity.hex]?.string?.hexaData
    }

    mutating func setSignerId(_ signerId: Data, of identity: Data) {
        signerIds[identity.hex] = .string(signerId.hex)
    }

    /// This wallet's signer ID for each identity it opened, by the identity's public key, both in lowercase hex.
    private var signerIds: [String: JSONValue] {
        get {
            guard case let .object(signerIds) = parts[Self.signerIdsPart] else { return [:] }
            return signerIds
        }
        set { parts[Self.signerIdsPart] = newValue.isEmpty ? nil : .object(newValue) }
    }

    /// The parts of `other` that are missing here. Signer IDs are compared identity by identity.
    func missing(from other: PaykitWalletBackup) -> PaykitWalletBackup {
        var missing = PaykitWalletBackup(parts: Self.missing(from: other.parts, in: parts))
        missing.signerIds = Self.missing(from: other.signerIds, in: signerIds)
        return missing
    }

    /// Takes the parts of `other` that are missing here; what is here already stays.
    mutating func add(_ other: PaykitWalletBackup) {
        let missing = missing(from: other)
        let signerIds = signerIds.merging(missing.signerIds) { _, added in added }
        parts.merge(missing.parts) { _, added in added }
        self.signerIds = signerIds
    }

    private static func missing(from other: [String: JSONValue], in own: [String: JSONValue]) -> [String: JSONValue] {
        other.filter { $0.value != .null && (own[$0.key] ?? .null) == .null }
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
