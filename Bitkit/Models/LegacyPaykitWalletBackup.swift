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
        let paykitWallet: PaykitWalletBackup?
    }

    init(paykitSdkBackupState: String? = nil, paykitPaymentState: [String: JSONValue]? = nil) {
        self.paykitSdkBackupState = paykitSdkBackupState
        self.paykitPaymentState = paykitPaymentState
    }

    init(_ payload: WalletBackupV1) {
        self.init(paykitSdkBackupState: payload.paykitSdkBackupState, paykitPaymentState: payload.paykitPaymentState?.legacyPaykitState)
    }

    /// The `paykitPaymentState` a wallet backup writes: these fields with the live attempt, nil when there is neither.
    ///
    /// 3.2.0 restores an attempt that pays a v0.1 request only beside its started on-chain proof. An attempt made after the
    /// last backup has its proof only on this device, in `localProofs`, so it is added; without a proof anywhere this
    /// throws, which defers the upload as 3.2.0 did, rather than write a backup 3.2.0 refuses.
    func paymentState(
        activeOnchainAttempt: OnchainSendAttemptBackup?,
        localProofs: [[String: JSONValue]] = []
    ) throws -> WalletBackupPaymentState? {
        guard paykitPaymentState != nil || activeOnchainAttempt != nil else { return nil }
        var state = paykitPaymentState ?? [:]
        // Only a v0.1 request payment names its payer; a v0.2 one has no v0.1 proof to keep.
        if let attempt = activeOnchainAttempt, let request = attempt.requestId, attempt.payerIdentity != nil {
            let pending: [JSONValue] = if case let .array(proofs) = state["pendingProofs"] {
                proofs
            } else {
                []
            }
            let isBackedUp = pending.contains { proof in
                guard case let .object(fields) = proof, case let .object(id) = fields["requestId"] else { return false }
                let startsAt: String?
                switch id["billingPeriodStartsAt"] ?? .null {
                case .null: startsAt = nil
                case let .string(value): startsAt = value
                default: return false
                }
                return Self.samePeriodStart(startsAt, request.billingPeriodStartsAt) && Self.proof(fields, startedFor: attempt, request: request)
            }
            if !isBackedUp {
                // 3.2.0 kept a request's period on the proof, and only as a date on its request id: an unperiodic request
                // matches a proof with neither, a periodic one a proof whose period starts at the same instant.
                guard let local = localProofs.first(where: { local in
                    let isPeriodMatch = if let startsAt = request.billingPeriodStartsAt {
                        Self.localPeriod(local).map { Self.samePeriodStart($0.startsAt, startsAt) } ?? false
                    } else {
                        local["billingPeriod"] ?? .null == .null && Self.localRequestPeriodStart(local) == .null
                    }
                    return isPeriodMatch && Self.proof(local, startedFor: attempt, request: request)
                }) else { throw OnchainSendAttemptError.unresolved }
                state["pendingProofs"] = .array(pending + [.object(Self.backupProof(local))])
            }
        }
        return WalletBackupPaymentState(activeOnchainAttempt: activeOnchainAttempt, legacyPaykitState: state)
    }

    /// The proofs 3.2.0 kept on this device, as it stored them.
    static func localProofs(load: () throws -> Data? = { try Keychain.load(key: .paykitPendingPaymentProofs) }) throws -> [[String: JSONValue]] {
        guard let data = try load(),
              case let .array(proofs) = try JSONDecoder().decode([String: JSONValue].self, from: data)["proofs"] else { return [] }
        return proofs.compactMap {
            if case let .object(fields) = $0 {
                fields
            } else {
                nil
            }
        }
    }

    /// The match 3.2.0's restore looks for: the payer's started on-chain proof of this request, to this address and amount.
    private static func proof(
        _ fields: [String: JSONValue], startedFor attempt: OnchainSendAttemptBackup, request: OnchainSendAttemptBackup.RequestID
    ) -> Bool {
        guard case let .string(identity) = fields["identity"], let payer = attempt.payerIdentity,
              PubkyPublicKeyFormat.matches(identity, payer),
              case let .object(id) = fields["requestId"],
              id["paymentRequestId"] == .string(request.paymentRequestId), id["counterparty"] == .string(request.counterparty),
              fields["kind"] == .string("bitcoin-onchain-txid"), fields["paymentStarted"] == .bool(true),
              fields["onchainAddress"] == .string(attempt.address),
              number(fields["onchainAmountSats"]).map(String.init) == attempt.amountSats
        else { return false }
        let walletId = fields["onchainWalletId"] ?? .null
        return walletId == .null || walletId == .string(WalletScope.default)
    }

    private static func number(_ value: JSONValue?) -> UInt64? {
        switch value {
        case let .int(number): UInt64(exactly: number)
        case let .uint(number): number
        default: nil
        }
    }

    /// Whether two period starts name the same instant, however each is spelled; none matches only none.
    private static func samePeriodStart(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): BackupTimestamp.date(lhs).map { $0 == BackupTimestamp.date(rhs) } ?? false
        default: false
        }
    }

    private static func localRequestPeriodStart(_ local: [String: JSONValue]) -> JSONValue {
        guard case let .object(id) = local["requestId"] else { return .null }
        return id["billingPeriodStartsAt"] ?? .null
    }

    /// The billing period of a proof 3.2.0 kept on this device, as the timestamps its backup writes.
    private static func localPeriod(_ local: [String: JSONValue]) -> (startsAt: String, endsAt: String)? {
        guard case let .object(period) = local["billingPeriod"],
              case let .string(startsAt) = period["startsAtTimestamp"], case let .string(endsAt) = period["endsAtTimestamp"]
        else { return nil }
        return (startsAt, endsAt)
    }

    /// A stored proof in the backup's shape: the fields 3.2.0 backs up, with the period's start on the request id.
    private static func backupProof(_ local: [String: JSONValue]) -> [String: JSONValue] {
        let kept = [
            "identity", "paymentAppId", "paymentEndpointIdentifier", "kind", "paymentStarted", "paymentIdentifier", "proofData",
            "conversionQuoteId", "allowanceId", "onchainAddress", "onchainAmountSats", "onchainWalletId", "hardwareSignedTransaction",
            "hardwareMiningFeeSats", "hardwareFeeRate", "hardwareTotalSpent", "hardwareDispatchAttempted", "privatePaymentListVersion",
            "previousPrivatePaymentListVersion", "onchainAcceptanceVerified",
        ]
        var proof = local.filter { kept.contains($0.key) }
        let period = localPeriod(local)
        if case let .object(id) = local["requestId"] {
            proof["requestId"] = .object([
                "paymentRequestId": id["paymentRequestId"] ?? .null, "counterparty": id["counterparty"] ?? .null,
                "billingPeriodStartsAt": period.map { .string($0.startsAt) } ?? .null,
            ])
        }
        proof["billingPeriod"] = period.map { .object(["startsAt": .string($0.startsAt), "endsAt": .string($0.endsAt)]) } ?? .null
        proof["onchainMatchingTransactionIdsBeforeAttempt"] = local["onchainMatchingTransactionIdsBeforeAttempt"] ?? .array([])
        if proof["onchainMatchingTransactionIdsBeforeAttempt"] == .null {
            proof["onchainMatchingTransactionIdsBeforeAttempt"] = .array([])
        }
        return proof
    }

    func save(to storage: Storage = .keychain) throws {
        try storage.save(JSONEncoder().encode(self))
    }

    /// The fields kept on this device. A wallet that never restored, as after an update from a version that still wrote
    /// them, takes them once from its remote wallet backup, so its first upload does not drop them. A failed or unreadable read
    /// throws, which defers that upload.
    static func retained(
        storage: Storage = .keychain,
        walletStorage: PaykitWalletBackupRecord.Storage = .keychain,
        fetchRemote: () async throws -> Data?
    ) async throws -> Self {
        if let data = try storage.load() {
            return try JSONDecoder().decode(Self.self, from: data)
        }
        // Counted before the read, so a sign-out or restore that writes meanwhile keeps what it wrote.
        let walletWrites = walletStorage.writeCount
        let remote = try await fetchRemote()
        // A remote backup that can't be read throws rather than counting as one without these fields.
        let fields = try remote.map { try JSONDecoder().decode(RemoteFields.self, from: $0) }
        let retained = Self(
            paykitSdkBackupState: fields?.paykitSdkBackupState,
            paykitPaymentState: fields?.paykitPaymentState?.filter { $0.key != "activeOnchainAttempt" }
        )
        // The Paykit v0.2 wallet's last backup, kept the same way while no wallet has opened here to back it up. One an
        // identity left behind at sign-out stays left.
        if let wallet = fields?.paykitWallet, try walletStorage.load() == nil {
            _ = try PaykitWalletBackupRecord(backup: wallet).save(to: walletStorage, ifWriteCount: walletWrites)
        }
        try retained.save(to: storage)
        return retained
    }
}
