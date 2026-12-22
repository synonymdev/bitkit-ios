import Combine
import Foundation

/// The wallet backup's `paykitWallet`: what a restored wallet needs to carry on with Paykit where it left off. Any part may be
/// missing, and one this version doesn't know is written back as it was read. Shared with bitkit-android, which spells the
/// parts the same way.
struct PaykitWalletBackup: Codable, Equatable {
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

    /// Which signer of the identity this wallet is, in lowercase hex. A restored wallet carries on as that signer by it.
    var signerId: Data? {
        get { parts["signerId"]?.string?.hexaData }
        set { parts["signerId"] = newValue.map { .string($0.hex) } }
    }

    /// The parts of `other` that are missing here.
    func missing(from other: PaykitWalletBackup) -> PaykitWalletBackup {
        PaykitWalletBackup(parts: other.parts.filter { $0.value != .null && (parts[$0.key] ?? .null) == .null })
    }

    /// Takes the parts of `other` that are missing here; what is here already stays.
    mutating func add(_ other: PaykitWalletBackup) {
        parts.merge(missing(from: other).parts) { _, added in added }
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
