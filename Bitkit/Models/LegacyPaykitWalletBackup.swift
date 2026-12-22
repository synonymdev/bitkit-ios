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

    var object: [String: JSONValue]? {
        if case let .object(value) = self {
            value
        } else {
            nil
        }
    }

    var array: [JSONValue]? {
        if case let .array(value) = self {
            value
        } else {
            nil
        }
    }

    var string: String? {
        if case let .string(value) = self {
            value
        } else {
            nil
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
        /// The payment proofs and USDT payments 3.2.0 recorded on this device, as it stored them.
        var loadProofs: () throws -> Data?
        var loadUsdtPayments: () throws -> Data?

        static let keychain = Storage(
            load: { try Keychain.load(key: .legacyPaykitWalletBackup) },
            save: { try Keychain.upsert(key: .legacyPaykitWalletBackup, data: $0) },
            loadProofs: { try Keychain.load(key: .paykitPendingPaymentProofs) },
            loadUsdtPayments: { try Keychain.load(key: .paykitUsdtPayments) }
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
    ///
    /// 3.2.0 restores an attempt that pays a v0.1 request only beside its started on-chain proof. Without that proof this
    /// throws, which defers the upload as 3.2.0 did, rather than write a backup 3.2.0 refuses.
    func paymentState(activeOnchainAttempt: OnchainSendAttemptBackup?) throws -> WalletBackupPaymentState? {
        guard paykitPaymentState != nil || activeOnchainAttempt != nil else { return nil }
        let state = paykitPaymentState ?? [:]
        var activeAttempt = activeOnchainAttempt
        // Only a v0.1 request payment names its payer; a v0.2 one has no v0.1 proof to keep.
        if let attempt = activeOnchainAttempt, let request = attempt.requestId, attempt.payerIdentity != nil {
            let proofs = (state["pendingProofs"]?.array ?? []).compactMap(\.object)
            guard let proof = proofs.first(where: { Self.proof($0, startedFor: attempt, request: request) }) else {
                throw OnchainSendAttemptError.unresolved
            }
            // The attempt keeps its period's start as a date, which rounds a fraction the proof still spells out.
            activeAttempt?.requestId = .init(
                paymentRequestId: request.paymentRequestId, counterparty: request.counterparty,
                billingPeriodStartsAt: proof["requestId"]?.object?["billingPeriodStartsAt"]?.string
            )
        }
        return WalletBackupPaymentState(activeOnchainAttempt: activeAttempt, legacyPaykitState: state)
    }

    /// The match 3.2.0's restore looks for: the payer's started on-chain proof of this request, to this address and amount.
    private static func proof(
        _ fields: [String: JSONValue], startedFor attempt: OnchainSendAttemptBackup, request: OnchainSendAttemptBackup.RequestID
    ) -> Bool {
        guard let identity = fields["identity"]?.string, let payer = attempt.payerIdentity, PubkyPublicKeyFormat.matches(identity, payer),
              let id = fields["requestId"]?.object,
              id["paymentRequestId"] == .string(request.paymentRequestId), id["counterparty"] == .string(request.counterparty),
              samePeriodStart(id["billingPeriodStartsAt"]?.string, request.billingPeriodStartsAt),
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

    func save(to storage: Storage = .keychain) throws {
        try storage.save(JSONEncoder().encode(self))
    }

    /// The fields kept on this device. A wallet that never restored, as after an update from a version that still wrote
    /// them, takes them once from its remote wallet backup and adds the payments that version recorded here, so its first
    /// upload drops neither. A failed or unreadable read throws, which defers that upload.
    static func retained(storage: Storage = .keychain, fetchRemote: () async throws -> Data?) async throws -> Self {
        if let data = try storage.load() {
            return try JSONDecoder().decode(Self.self, from: data)
        }
        let remote = try await fetchRemote()
        // A remote backup that can't be read throws rather than counting as one without these fields.
        let fields = try remote.map { try JSONDecoder().decode(RemoteFields.self, from: $0) }
        let retained = try Self(
            paykitSdkBackupState: fields?.paykitSdkBackupState,
            paykitPaymentState: addingLocalPayments(from: storage, to: fields?.paykitPaymentState?.filter { $0.key != "activeOnchainAttempt" })
        )
        try retained.save(to: storage)
        return retained
    }
}

// MARK: - Payments 3.2.0 recorded on this device

private extension LegacyPaykitWalletBackup {
    /// `state` with the payments 3.2.0 recorded on this device, in the shape it backed them up. A local record replaces the
    /// backup's copy of it, which can only be older.
    static func addingLocalPayments(from storage: Storage, to state: [String: JSONValue]?) throws -> [String: JSONValue]? {
        let proofs = try records("proofs", in: storage.loadProofs()).map(backupProof)
        let usdtPayments = try storage.loadUsdtPayments()
        let attempts = try records("attempts", in: usdtPayments).map(backupUsdtAttempt)
        let receipts = try records("receipts", in: usdtPayments).map(backupUsdtReceipt)
        guard !proofs.isEmpty || !attempts.isEmpty || !receipts.isEmpty else { return state }

        var state = state ?? [:]
        state["pendingProofs"] = merged(proofs, into: state["pendingProofs"]) { proof in
            let id = proof["requestId"]?.object
            return [proof["identity"], id?["paymentRequestId"], id?["counterparty"], id?["billingPeriodStartsAt"] ?? .null]
        }
        var usdt = state["usdt"]?.object ?? [:]
        usdt["attempts"] = merged(attempts, into: usdt["attempts"]) { [$0["wallet"], $0["quoteId"]] }
        usdt["receipts"] = merged(receipts, into: usdt["receipts"]) { [$0["wallet"], $0["paymentId"]] }
        state["usdt"] = .object(usdt)
        return state
    }

    static func records(_ key: String, in data: Data?) throws -> [[String: JSONValue]] {
        guard let data else { return [] }
        return try (JSONDecoder().decode([String: JSONValue].self, from: data)[key]?.array ?? []).compactMap(\.object)
    }

    static func merged(
        _ local: [[String: JSONValue]], into backedUp: JSONValue?, id: ([String: JSONValue]) -> [JSONValue?]
    ) -> JSONValue {
        let localIds = local.map(id)
        let others = (backedUp?.array ?? []).filter { record in record.object.map { !localIds.contains(id($0)) } ?? true }
        return .array(others + local.map(JSONValue.object))
    }

    static func backupProof(_ local: [String: JSONValue]) -> [String: JSONValue] {
        let kept = [
            "identity", "paymentAppId", "paymentEndpointIdentifier", "kind", "paymentStarted", "paymentIdentifier", "proofData",
            "conversionQuoteId", "allowanceId", "onchainAddress", "onchainAmountSats", "onchainWalletId", "hardwareSignedTransaction",
            "hardwareMiningFeeSats", "hardwareFeeRate", "hardwareTotalSpent", "hardwareDispatchAttempted", "privatePaymentListVersion",
            "previousPrivatePaymentListVersion", "onchainAcceptanceVerified",
        ]
        var proof = local.filter { kept.contains($0.key) }
        proof["requestId"] = backupRequestId(local)
        proof["billingPeriod"] = backupPeriod(local)
        proof["onchainMatchingTransactionIdsBeforeAttempt"] = .array(local["onchainMatchingTransactionIdsBeforeAttempt"]?.array ?? [])
        return proof
    }

    static func backupUsdtAttempt(_ local: [String: JSONValue]) -> [String: JSONValue] {
        var attempt = local
        attempt["requestId"] = backupRequestId(local)
        attempt["billingPeriod"] = backupPeriod(local)
        return attempt
    }

    static func backupUsdtReceipt(_ local: [String: JSONValue]) -> [String: JSONValue] {
        var receipt = local
        receipt["requestId"] = backupRequestId(local)
        receipt["amount"] = nil
        receipt["amountAtomic"] = local["amount"]?.object?["atomic"]
        receipt["receivedAt"] = nil
        receipt["receivedAtMillis"] = date(local["receivedAt"]).map { .int(Int64($0.timeIntervalSince1970 * 1000)) }
        return receipt
    }

    /// The device kept a period's start on the request id only as a date; the backup writes the period's own timestamp there.
    static func backupRequestId(_ local: [String: JSONValue]) -> JSONValue {
        guard var id = local["requestId"]?.object else { return .null }
        id["billingPeriodStartsAt"] = local["billingPeriod"]?.object?["startsAtTimestamp"]
            ?? date(id["billingPeriodStartsAt"]).map { .string(BackupTimestamp.string($0)) } ?? .null
        return .object(id)
    }

    static func backupPeriod(_ local: [String: JSONValue]) -> JSONValue {
        guard let period = local["billingPeriod"]?.object else { return .null }
        return .object(["startsAt": period["startsAtTimestamp"] ?? .null, "endsAt": period["endsAtTimestamp"] ?? .null])
    }

    static func date(_ value: JSONValue?) -> Date? {
        switch value {
        case let .int(seconds): Date(timeIntervalSinceReferenceDate: Double(seconds))
        case let .double(seconds): Date(timeIntervalSinceReferenceDate: seconds)
        default: nil
        }
    }
}
