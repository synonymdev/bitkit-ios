import Foundation

/// A JSON value kept as read, for backup data this app version does not interpret but must write back unchanged.
enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(UInt64.self) {
            self = .uint(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = try .object(container.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .uint(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

/// The wallet backup's `paykitPaymentState`: the unresolved on-chain send this app backs up, and the Paykit v0.1 payment
/// state (subscriptions, proofs, USDT payments, allowances, receipts) kept as the backup held it until a later version
/// migrates it.
struct WalletBackupPaymentState: Codable, Equatable {
    var activeOnchainAttempt: OnchainSendAttemptBackup?
    /// Every key but `activeOnchainAttempt`.
    var legacyPaykitState: [String: JSONValue]

    private static let activeOnchainAttemptKey = "activeOnchainAttempt"

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? {
            nil
        }

        init(_ stringValue: String) {
            self.stringValue = stringValue
        }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue _: Int) {
            nil
        }
    }

    init(activeOnchainAttempt: OnchainSendAttemptBackup?, legacyPaykitState: [String: JSONValue] = [:]) {
        self.activeOnchainAttempt = activeOnchainAttempt
        self.legacyPaykitState = legacyPaykitState.filter { $0.key != Self.activeOnchainAttemptKey }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        activeOnchainAttempt = try container.decodeIfPresent(OnchainSendAttemptBackup.self, forKey: Key(Self.activeOnchainAttemptKey))
        var legacy: [String: JSONValue] = [:]
        for key in container.allKeys where key.stringValue != Self.activeOnchainAttemptKey {
            legacy[key.stringValue] = try container.decode(JSONValue.self, forKey: key)
        }
        legacyPaykitState = legacy
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        var state = legacyPaykitState
        state[Self.activeOnchainAttemptKey] = nil
        // Readers of the Paykit v0.1 format, Bitkit Android among them, require these two.
        state["subscriptions"] = state["subscriptions"] ?? .object([:])
        state["pendingProofs"] = state["pendingProofs"] ?? .array([])
        for (key, value) in state {
            try container.encode(value, forKey: Key(key))
        }
        try container.encodeIfPresent(activeOnchainAttempt, forKey: Key(Self.activeOnchainAttemptKey))
    }
}

/// The Paykit v0.1 fields of the wallet backup that this version no longer reads. Every wallet backup writes them back
/// unchanged, so a later version can still migrate them. Kept in the keychain, which a wipe clears.
struct LegacyPaykitWalletBackup: Codable, Equatable {
    var paykitSdkBackupState: String?
    /// `paykitPaymentState` without its on-chain attempt, which comes from the live attempt.
    var paykitPaymentState: [String: JSONValue]?

    struct Storage {
        var load: () throws -> Data?
        var save: (Data) throws -> Void

        static let keychain = Storage(
            load: { try Keychain.load(key: .legacyPaykitWalletBackup) },
            save: { try Keychain.upsert(key: .legacyPaykitWalletBackup, data: $0) }
        )
    }

    /// Reads only these fields, so a field this version can't read elsewhere in the backup never drops them.
    private struct RemoteFields: Decodable {
        let paykitSdkBackupState: String?
        let paykitPaymentState: [String: JSONValue]?
    }

    init(paykitSdkBackupState: String? = nil, paykitPaymentState: [String: JSONValue]? = nil) {
        self.paykitSdkBackupState = paykitSdkBackupState
        self.paykitPaymentState = paykitPaymentState
    }

    init(_ payload: WalletBackupV1) {
        self.init(paykitSdkBackupState: payload.paykitSdkBackupState, paykitPaymentState: payload.paykitPaymentState?.legacyPaykitState)
    }

    /// The `paykitPaymentState` a wallet backup writes: these fields with the live attempt, nil when there is neither.
    func paymentState(activeOnchainAttempt: OnchainSendAttemptBackup?) -> WalletBackupPaymentState? {
        guard paykitPaymentState != nil || activeOnchainAttempt != nil else { return nil }
        return WalletBackupPaymentState(activeOnchainAttempt: activeOnchainAttempt, legacyPaykitState: paykitPaymentState ?? [:])
    }

    func save(to storage: Storage = .keychain) throws {
        try storage.save(JSONEncoder().encode(self))
    }

    /// The fields kept on this device. A wallet that never restored, as after an update from a version that still wrote
    /// them, takes them once from its remote wallet backup, so its first upload does not drop them. A failed or unreadable read
    /// throws, which defers that upload.
    static func retained(storage: Storage = .keychain, fetchRemote: () async throws -> Data?) async throws -> Self {
        if let data = try storage.load() {
            return try JSONDecoder().decode(Self.self, from: data)
        }
        let remote = try await fetchRemote()
        // A remote backup that can't be read throws rather than counting as one without these fields.
        let fields = try remote.map { try JSONDecoder().decode(RemoteFields.self, from: $0) }
        let retained = Self(
            paykitSdkBackupState: fields?.paykitSdkBackupState,
            paykitPaymentState: fields?.paykitPaymentState?.filter { $0.key != "activeOnchainAttempt" }
        )
        try retained.save(to: storage)
        return retained
    }
}
