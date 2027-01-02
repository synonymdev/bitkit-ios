import Foundation

/// A JSON value kept as read, for backup data this app version does not interpret but must write back unchanged.
enum JSONValue: Codable, Hashable {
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

    /// Adds the fields of `other` that are missing here, at every level; what is here already stays.
    func addingMissing(from other: JSONValue) -> JSONValue {
        guard case let .object(own) = self, case let .object(theirs) = other else { return self == .null ? other : self }
        return .object(own.merging(theirs) { $0.addingMissing(from: $1) })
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

/// The Paykit v0.1 fields of the wallet backup that this version no longer reads. Every wallet backup writes them back,
/// but for a proof `paymentState` leaves out, so a later version can still migrate them. Kept in the keychain, which a wipe
/// clears.
struct LegacyPaykitWalletBackup: Codable, Equatable {
    var paykitSdkBackupState: String?
    /// `paykitPaymentState` without its on-chain attempt, which comes from the live attempt.
    var paykitPaymentState: [String: JSONValue]?

    struct Storage {
        var load: () throws -> Data?
        var save: (Data) throws -> Void
        /// What 3.2.0 recorded on this device, as it stored it.
        var loadProofs: () throws -> Data?
        var saveProofs: (Data) throws -> Void
        var loadUsdtPayments: () throws -> Data?
        var loadSubscriptions: () throws -> Data?
        var loadAcceptedRequests: () throws -> Data?
        var loadAllowances: () throws -> Data?
        var loadSentReceipts: () -> [String: Any]?
        var loadPaymentLists: () -> Data?

        static let keychain = Storage(
            load: { try Keychain.load(key: .legacyPaykitWalletBackup) },
            save: { try Keychain.upsert(key: .legacyPaykitWalletBackup, data: $0) },
            loadProofs: { try Keychain.load(key: .paykitPendingPaymentProofs) },
            saveProofs: { try Keychain.upsert(key: .paykitPendingPaymentProofs, data: $0) },
            loadUsdtPayments: { try Keychain.load(key: .paykitUsdtPayments) },
            loadSubscriptions: { try Keychain.load(key: .paykitSubscriptionState) },
            loadAcceptedRequests: { try Keychain.load(key: .paykitAcceptedPaymentRequests) },
            loadAllowances: { try Keychain.load(key: .paykitAllowanceState) },
            loadSentReceipts: { UserDefaults.standard.dictionary(forKey: "paykitOutboundDelivery") },
            loadPaymentLists: { UserDefaults.standard.data(forKey: "privatePaykitCacheState") }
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

    /// The fields of a restored wallet backup. 3.2 uploaded its USDT payments with every recovery record too, so those can be
    /// ahead of the wallet backup.
    init(_ payload: WalletBackupV1, recoveredUsdtPayments: [JSONValue]) {
        self.init(payload)
        for usdt in recoveredUsdtPayments {
            paykitPaymentState = Self.merged(paykitPaymentState ?? [:], with: ["usdt": usdt])
        }
    }

    /// The `paykitPaymentState` a wallet backup writes: these fields with the live attempt, nil when there is neither.
    ///
    /// 3.2.0 restores an attempt that pays a v0.1 request only beside its started on-chain proof. Without that proof this
    /// throws, which defers the upload as 3.2.0 did, rather than write a backup 3.2.0 refuses. A started on-chain proof goes
    /// up only with its attempt: restored without it, 3.2 never backs up the wallet again.
    func paymentState(activeOnchainAttempt: OnchainSendAttemptBackup?) throws -> WalletBackupPaymentState? {
        guard paykitPaymentState != nil || activeOnchainAttempt != nil else { return nil }
        var state = paykitPaymentState ?? [:]
        let pendingProofs = state["pendingProofs"]?.array ?? []
        var attemptProof: JSONValue?
        var activeAttempt = activeOnchainAttempt
        // Only a v0.1 request payment names its payer; a v0.2 one has no v0.1 proof to keep.
        if let attempt = activeOnchainAttempt, let request = attempt.requestId, attempt.payerIdentity != nil {
            guard let proof = pendingProofs.compactMap(\.object).first(where: {
                Self.proof($0, startedBy: attempt.payerIdentity, for: request, to: attempt.address, amountSats: attempt.amountSats)
            }) else {
                throw OnchainSendAttemptError.unresolved
            }
            attemptProof = .object(proof)
            // The attempt keeps its period's start as a date, which rounds a fraction the proof still spells out.
            activeAttempt?.requestId = .init(
                paymentRequestId: request.paymentRequestId, counterparty: request.counterparty,
                billingPeriodStartsAt: proof["requestId"]?.object?["billingPeriodStartsAt"]?.string
            )
        }
        if !pendingProofs.isEmpty {
            state["pendingProofs"] = .array(pendingProofs.filter { $0 == attemptProof || !Self.needsAttempt($0) })
        }
        return WalletBackupPaymentState(activeOnchainAttempt: activeAttempt, legacyPaykitState: state)
    }

    /// Whether 3.2 settles this proof only through its on-chain attempt: a started one of the node wallet not yet seen
    /// accepted.
    private static func needsAttempt(_ proof: JSONValue) -> Bool {
        guard let fields = proof.object, fields["kind"] == .string("bitcoin-onchain-txid"), fields["paymentStarted"] == .bool(true),
              fields["onchainAcceptanceVerified"] != .bool(true)
        else { return false }
        return isNodeWallet(fields["onchainWalletId"])
    }

    private static func isNodeWallet(_ walletId: JSONValue?) -> Bool {
        [nil, .null, .string(WalletScope.default)].contains(walletId)
    }

    /// The match 3.2.0's restore looks for: the payer's started on-chain proof of this request, to this address and amount.
    private static func proof(
        _ fields: [String: JSONValue], startedBy payer: String?, for request: OnchainSendAttemptBackup.RequestID,
        to address: String, amountSats: String
    ) -> Bool {
        guard let identity = fields["identity"]?.string, let payer, PubkyPublicKeyFormat.matches(identity, payer),
              let id = fields["requestId"]?.object,
              id["paymentRequestId"] == .string(request.paymentRequestId), id["counterparty"] == .string(request.counterparty),
              samePeriodStart(id["billingPeriodStartsAt"]?.string, request.billingPeriodStartsAt),
              fields["kind"] == .string("bitcoin-onchain-txid"), fields["paymentStarted"] == .bool(true),
              fields["onchainAddress"] == .string(address),
              number(fields["onchainAmountSats"]).map(String.init) == amountSats
        else { return false }
        return isNodeWallet(fields["onchainWalletId"])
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
    /// them, takes them once from its remote wallet backup and adds what that version recorded here, so its first upload
    /// drops neither. A failed or unreadable read throws, which defers that upload. `sending` is this device's on-chain send
    /// still under way. `whileCurrent` runs the write, or throws once the wallet was wiped.
    static func retained(
        storage: Storage = .keychain, sending: OnchainSendAttempt? = nil,
        whileCurrent: (() throws -> Void) throws -> Void = { try $0() }, fetchRemote: () async throws -> Data?
    ) async throws -> Self {
        if let data = try storage.load() {
            return try JSONDecoder().decode(Self.self, from: data)
        }
        let remote = try await fetchRemote()
        // A remote backup that can't be read throws rather than counting as one without these fields.
        let fields = try remote.map { try JSONDecoder().decode(RemoteFields.self, from: $0) }
        // The wallet backup and the import from 3.2 can both be here: whoever comes second takes what the first one kept.
        return try updateLock.withLock {
            if let data = try storage.load() {
                return try JSONDecoder().decode(Self.self, from: data)
            }
            let retained = try Self(
                paykitSdkBackupState: fields?.paykitSdkBackupState.map {
                    keepingUsedPaymentLists(of: storage.loadPaymentLists().flatMap(usedPaymentLists), in: $0)
                },
                paykitPaymentState: addingLocalRecords(from: storage, to: fields?.paykitPaymentState.map(withoutSend), sending: sending)
            )
            try whileCurrent { try retained.save(to: storage) }
            return retained
        }
    }

    /// The `paykitPaymentState` of an uploaded copy without its on-chain attempt and that one's proof: the attempt isn't
    /// applied here, and may have ended on this device.
    static func withoutSend(_ state: [String: JSONValue]) -> [String: JSONValue] {
        var state = state
        state["activeOnchainAttempt"] = nil
        if let proofs = state["pendingProofs"]?.array {
            state["pendingProofs"] = .array(proofs.filter { !needsAttempt($0) })
        }
        return state
    }

    /// Adds what another device still on 3.2 recorded since these fields were taken, so later uploads keep it too. `sending`
    /// is this device's on-chain send still under way.
    static func add(
        _ state: [String: JSONValue], sdkState: String? = nil, sending: OnchainSendAttempt?, to storage: Storage = .keychain
    ) throws {
        try updateLock.withLock {
            guard let data = try storage.load() else { return }
            var retained = try JSONDecoder().decode(Self.self, from: data)
            if let sdkState {
                retained.paykitSdkBackupState = keepingUsedPaymentLists(of: retained.paykitSdkBackupState, in: sdkState)
            }
            if !state.isEmpty {
                retained.paykitPaymentState = merged(retained.paykitPaymentState ?? [:], with: state, sending: sending)
            }
            try retained.save(to: storage)
        }
    }

    /// Adds the USDT payments of the recovery records. The first upload takes the fields of `walletBackup` only while none
    /// are kept, so they are taken along here.
    static func add(
        usdtPayments: [JSONValue], walletBackup: Data?, sending: OnchainSendAttempt?, to storage: Storage = .keychain
    ) async throws {
        _ = try await retained(storage: storage, sending: sending) { walletBackup }
        for usdt in usdtPayments {
            try add(["usdt": usdt], sending: sending, to: storage)
        }
    }

    /// The settlement IDs of the USDT transfers 3.2 recorded for a v0.1 request, also of those that came too late, too early or
    /// with too little. Only the ID is read, so an entry that lacks another field still counts.
    ///
    /// Until the fields are taken, what 3.2 kept on this device tells. A wallet with neither has none, unless its restore is
    /// unfinished. Throws then, and while the records can't be read, as nobody knows.
    static func recordedUsdtTransfers(
        storage: Storage = .keychain, isRestorePending: () -> Bool = { BackupService.shared.hasPendingWalletRestore() }
    ) throws -> Set<String> {
        // First, as a restore keeps the fields before it ends.
        guard !isRestorePending() else { throw RestorePending() }
        let usdt: JSONValue? = if let data = try storage.load() {
            try JSONDecoder().decode(Self.self, from: data).paykitPaymentState?["usdt"]
        } else {
            try storage.loadUsdtPayments().map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        }
        guard let usdt, usdt != .null else { return [] }
        let payments = try JSONDecoder().decode(UsdtPayments.self, from: JSONEncoder().encode(usdt))
        return Set((payments.receipts ?? []).map { $0.paymentId.lowercased() })
    }

    private struct RestorePending: Error {}

    private struct UsdtPayments: Decodable {
        struct Receipt: Decodable {
            let paymentId: String
        }

        let receipts: [Receipt]?
    }

    /// Drops the proof of a v0.1 request's send that was released, as nothing sends that proof any more.
    static func retireProof(of attempt: OnchainSendAttempt, in storage: Storage = .keychain) throws {
        try changeProof(of: attempt, in: storage) { _ in nil }
    }

    /// Marks the proof of a v0.1 request's accepted send as 3.2 marks a settled one. It then stays in the backup without its
    /// send, and a 3.2 phone restored from it still knows that the request is paid.
    static func settleProof(of attempt: OnchainSendAttempt, in storage: Storage = .keychain) throws {
        guard let txid = attempt.txid?.lowercased() else { return }
        let settled: [String: JSONValue] = [
            "paymentIdentifier": .string(txid), "proofData": .string(txid), "onchainAcceptanceVerified": .bool(true),
        ]
        try changeProof(of: attempt, in: storage) { $0.merging(settled) { $1 } }
    }

    /// Whether `attempt` still has to settle this proof. A settled one stays as it is: another phone may have paid.
    private static func isProof(_ fields: [String: JSONValue], of attempt: OnchainSendAttempt) -> Bool {
        guard fields["onchainAcceptanceVerified"] != .bool(true),
              let request = attempt.requestId.map(OnchainSendAttemptBackup.RequestID.init)
        else { return false }
        return proof(
            fields, startedBy: attempt.recoveryContext?.paymentIdentity, for: request, to: attempt.address,
            amountSats: String(attempt.amountSats)
        )
    }

    /// Changes the proof `attempt` started, or drops it for nil. Until the first upload after an update takes the fields, it
    /// is still among the records 3.2 kept.
    private static func changeProof(
        of attempt: OnchainSendAttempt, in storage: Storage, _ change: ([String: JSONValue]) -> [String: JSONValue]?
    ) throws {
        guard attempt.requestId != nil, attempt.recoveryContext?.paymentIdentity != nil else { return }
        // Nil when there is nothing to change, so nothing is saved either.
        func changed(_ proofs: JSONValue?, _ backedUp: ([String: JSONValue]) -> [String: JSONValue]) -> JSONValue? {
            guard let proofs = proofs?.array else { return nil }
            let updated = proofs.compactMap { entry in
                guard let fields = entry.object, isProof(backedUp(fields), of: attempt) else { return entry }
                return change(fields).map(JSONValue.object)
            }
            return updated == proofs ? nil : .array(updated)
        }
        // Fields that can't be read can't be backed up either, so they never hold up the payment.
        try updateLock.withLock {
            if let data = try storage.load() {
                guard var retained = try? JSONDecoder().decode(Self.self, from: data),
                      let proofs = changed(retained.paykitPaymentState?["pendingProofs"], { $0 })
                else { return }
                retained.paykitPaymentState?["pendingProofs"] = proofs
                try retained.save(to: storage)
            } else if let data = try storage.loadProofs(), var local = try? JSONDecoder().decode([String: JSONValue].self, from: data),
                      let proofs = changed(local["proofs"], backupProof)
            {
                local["proofs"] = proofs
                try storage.saveProofs(JSONEncoder().encode(local))
            }
        }
    }

    /// The fields kept on this device change one change at a time.
    private static let updateLock = NSLock()
}

// MARK: - Used payment lists

private extension LegacyPaykitWalletBackup {
    static let usedListVersions = "consumedPrivatePaymentListVersions"
    static let usedListOwners = "consumedPrivatePaymentListOwners"

    /// The private payment lists 3.2 marked as used on this device, in the fields its SDK backup state had for them.
    static func usedPaymentLists(stored: Data) -> String? {
        guard let contacts = (try? JSONDecoder().decode([String: JSONValue].self, from: stored))?["contacts"]?.object else { return nil }
        func marks(_ field: String) -> JSONValue {
            .object(contacts.compactMapValues { contact in contact.object?[field].flatMap { $0 == .null ? nil : $0 } })
        }
        return encoded([
            usedListVersions: marks("consumedPrivatePaymentListVersion"), usedListOwners: marks("consumedPrivatePaymentListOwner"),
        ])
    }

    /// The v0.1 SDK backup `state` with each contact's payment list that `other` marks as used later, or a restored 3.2 would
    /// pay to a used address again. A state this version can't read stays as it is.
    static func keepingUsedPaymentLists(of other: String?, in state: String) -> String {
        func fields(_ json: String) -> [String: JSONValue]? {
            try? JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
        }
        guard var backup = fields(state), let marks = other.flatMap(fields) else { return state }
        var versions = backup[usedListVersions]?.object ?? [:]
        var owners = backup[usedListOwners]?.object ?? [:]
        let later = (marks[usedListVersions]?.object ?? [:]).filter { contact, version in
            versions[contact].map { isGreater(version, than: $0) } ?? true
        }
        guard !later.isEmpty else { return state }
        for (contact, version) in later {
            versions[contact] = version
            owners[contact] = marks[usedListOwners]?.object?[contact]
        }
        backup[usedListVersions] = .object(versions)
        backup[usedListOwners] = .object(owners)
        return encoded(backup) ?? state
    }

    static func encoded(_ fields: [String: JSONValue]) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(fields)).map { String(decoding: $0, as: UTF8.self) }
    }
}

// MARK: - Merging two copies

extension LegacyPaykitWalletBackup {
    /// How a field of two copies' `paykitPaymentState` merges. This device's own entry stands where both copies have one, and
    /// a field without a rule keeps this device's value.
    private indirect enum MergeRule {
        /// Every entry of both lists, told apart by these fields or, with none given, by the whole entry. An entry both have
        /// merges by the second rule.
        case union(by: [String] = [], inBoth: MergeRule? = nil)
        /// The allowance journal's entry from the copy where its payment got further.
        case furtherPayment
        /// The proof or USDT attempt whose payment got further. The proof of `sending`, this device's on-chain send still under
        /// way, stays: that send settles it.
        case furtherProof(sending: OnchainSendAttempt? = nil)
        case greater
        case perKey(MergeRule)
        case fields([String: MergeRule])
    }

    private static func mergeRules(sending: OnchainSendAttempt?) -> MergeRule {
        .fields([
            "subscriptions": .perKey(.fields(["acceptances": .union(by: ["id"]), "presentedProposalIds": .union()])),
            "pendingProofs": .union(by: ["identity", "requestId"], inBoth: .furtherProof(sending: sending)),
            "usdt": .fields([
                "attempts": .union(by: ["wallet", "quoteId"], inBoth: .furtherProof()), "receipts": .union(by: ["wallet", "paymentId"]),
            ]),
            "acceptedOneTimeRequests": .perKey(.union()),
            "allowances": .perKey(.fields([
                "groups": .union(by: ["id"], inBoth: .fields(["allowanceIds": .union()])),
                "journal": .union(by: ["attemptId"], inBoth: .furtherPayment),
                "autoPaidSatsByAllowance": .perKey(.greater),
                "autoPaidRequestIds": .union(),
                "presentedProposalIds": .union(),
                "notifiedRequestIds": .union(),
                "lastTrustedTime": .greater,
                "ledgerRevisionFloor": .greater,
                "automaticSpends": .union(by: ["attemptId"]),
                "endedAllowanceIds": .union(),
            ])),
            "sentReceipts": .perKey(.union()),
        ])
    }

    /// `own` with every entry only `other` holds, so nothing either copy recorded is lost. `sending` is this device's on-chain
    /// send still under way.
    static func merged(
        _ own: [String: JSONValue], with other: [String: JSONValue], sending: OnchainSendAttempt? = nil
    ) -> [String: JSONValue] {
        merged(.object(own), with: .object(other), by: mergeRules(sending: sending)).object ?? own
    }

    private static func merged(_ own: JSONValue, with other: JSONValue, by rule: MergeRule?) -> JSONValue {
        guard own != .null else { return other }
        guard other != .null, let rule else { return own }
        switch rule {
        case let .union(fields, inBoth):
            return union(own, other, inBoth: inBoth) { entry in
                fields.isEmpty ? [entry.withoutNulls] : fields.map { entry.object?[$0]?.withoutNulls ?? .null }
            }
        case .furtherPayment:
            return journalStage(other) > journalStage(own) ? other : own
        case let .furtherProof(sending):
            if let sending, let fields = own.object, isProof(fields, of: sending) {
                return own
            }
            return proofStage(other) > proofStage(own) ? other : own
        case .greater:
            return isGreater(other, than: own) ? other : own
        case let .perKey(entryRule):
            return mergedFields(own, other) { _ in entryRule }
        case let .fields(rules):
            return mergedFields(own, other) { rules[$0] }
        }
    }

    private static func mergedFields(_ own: JSONValue, _ other: JSONValue, rule: (String) -> MergeRule?) -> JSONValue {
        guard let own = own.object, let other = other.object else { return own }
        let keys = Set(own.keys).union(other.keys)
        return .object(Dictionary(uniqueKeysWithValues: keys.map { key in
            (key, merged(own[key] ?? .null, with: other[key] ?? .null, by: rule(key)))
        }.filter { $0.1 != .null || own[$0.0] != nil }))
    }

    /// The entries only the other copy has, then this device's own.
    private static func union(_ own: JSONValue, _ other: JSONValue, inBoth: MergeRule?, id: (JSONValue) -> [JSONValue]) -> JSONValue {
        guard let entries = own.array, let others = other.array else { return own }
        let (ids, otherIds) = (entries.map(id), others.map(id))
        let added = zip(others, otherIds).filter { !ids.contains($0.1) }.map(\.0)
        return .array(added + zip(entries, ids).map { entry, id in
            otherIds.firstIndex(of: id).map { merged(entry, with: others[$0], by: inBoth) } ?? entry
        })
    }

    /// How far a payment got in the allowance journal; a stage this version doesn't know ranks as an unknown outcome.
    private static func journalStage(_ entry: JSONValue) -> Int {
        let stages = ["prepared", "submitted", "sending", "unknown", "sent", "failed", "succeeded"]
        return (entry.object?["stage"]?.string).flatMap(stages.firstIndex) ?? 3
    }

    /// How far the payment of a proof or a USDT attempt got: started, proven, its proof handed over.
    private static func proofStage(_ entry: JSONValue) -> Int {
        guard let fields = entry.object else { return 0 }
        if fields["proofQueued"] == .bool(true) {
            return 3
        }
        let isAccepted = fields["kind"] != .string("bitcoin-onchain-txid") || fields["onchainAcceptanceVerified"] == .bool(true)
        if fields["proofData"] ?? fields["proof"] ?? .null != .null, isAccepted {
            return 2
        }
        return fields["paymentStarted"] == .bool(true) ? 1 : 0
    }

    private static func isGreater(_ lhs: JSONValue, than rhs: JSONValue) -> Bool {
        if let lhs = lhs.string, let rhs = rhs.string {
            return lhs > rhs
        }
        guard let lhs = number(lhs), let rhs = number(rhs) else { return false }
        return lhs > rhs
    }
}

private extension JSONValue {
    /// Without null fields: Android writes them where iOS leaves the field out.
    var withoutNulls: JSONValue {
        object.map { .object($0.filter { $0.value != .null }.mapValues(\.withoutNulls)) } ?? self
    }
}

// MARK: - Records 3.2.0 kept on this device

private extension LegacyPaykitWalletBackup {
    /// `state` with the records 3.2.0 kept on this device, in the shape it backed them up. A local record replaces the
    /// backup's copy of it, which can only be older.
    static func addingLocalRecords(
        from storage: Storage, to state: [String: JSONValue]?, sending: OnchainSendAttempt?
    ) throws -> [String: JSONValue]? {
        let usdtPayments = try storage.loadUsdtPayments()
        let attempts = try records("attempts", in: usdtPayments).map(backupUsdtAttempt)
        let receipts = try records("receipts", in: usdtPayments).map(backupUsdtReceipt)
        let sentReceipts = (storage.loadSentReceipts() ?? [:]).compactMapValues { ($0 as? [String: Any])?["sentReceiptIds"] as? [String] }
        var local: [String: JSONValue] = try [
            "subscriptions": backupStates(storage.loadSubscriptions(), key: "subscriptionsByIdentity", backupSubscription),
            "pendingProofs": .array(records("proofs", in: storage.loadProofs()).map { .object(backupProof($0)) }),
            "acceptedOneTimeRequests": backupStates(storage.loadAcceptedRequests(), key: "idsByIdentity", backupAcceptedRequests),
            "allowances": backupAllowances(storage),
            "sentReceipts": .object(sentReceipts.filter { !$0.value.isEmpty }.mapValues { .array($0.map(JSONValue.string)) }),
        ]
        if !attempts.isEmpty || !receipts.isEmpty {
            local["usdt"] = .object(["attempts": .array(attempts.map(JSONValue.object)), "receipts": .array(receipts.map(JSONValue.object))])
        }
        local = local.filter { $0.value != .object([:]) && $0.value != .array([]) }
        guard !local.isEmpty else { return state }
        return merged(local, with: state ?? [:], sending: sending)
    }

    static func records(_ key: String, in data: Data?) throws -> [[String: JSONValue]] {
        guard let data else { return [] }
        return try (JSONDecoder().decode([String: JSONValue].self, from: data)[key]?.array ?? []).compactMap(\.object)
    }

    /// What the device kept for each identity under `key`, each in its backup form.
    static func backupStates(_ data: Data?, key: String?, _ backup: (JSONValue) -> JSONValue) throws -> JSONValue {
        guard let data else { return .object([:]) }
        let stored = try JSONDecoder().decode([String: JSONValue].self, from: data)
        let states = key.map { stored[$0]?.object ?? [:] } ?? stored
        return .object(Dictionary(states.map { (PubkyPublicKeyFormat.normalized($0.key) ?? $0.key, backup($0.value)) }) { first, _ in first })
    }

    static func backupSubscription(_ local: JSONValue) -> JSONValue {
        // The device kept each accepted subscription's id followed by its time in one list.
        let accepted = local.object?["acceptedAt"]?.array ?? []
        let acceptances = stride(from: 0, to: accepted.count - 1, by: 2).map { index in
            JSONValue.object(["id": accepted[index], "acceptedAt": timestamp(accepted[index + 1])])
        }
        return .object(["acceptances": .array(acceptances), "presentedProposalIds": local.object?["presentedProposalIds"] ?? .array([])])
    }

    static func backupAcceptedRequests(_ local: JSONValue) -> JSONValue {
        .array((local.array ?? []).map { backupRequestId(["requestId": $0]) })
    }

    /// 3.2.0 left allowance records it couldn't read out of the backup, so they never held up the rest of it.
    static func backupAllowances(_ storage: Storage) throws -> JSONValue {
        let stored = try storage.loadAllowances()
        do {
            return try backupStates(stored, key: nil, backupAllowanceState)
        } catch {
            Logger.warn("Left allowance records out of the wallet backup: \(error)", context: "LegacyPaykitWalletBackup")
            return .object([:])
        }
    }

    static func backupAllowanceState(_ local: JSONValue) -> JSONValue {
        var state = local.object ?? [:]
        for key in ["groups", "journal", "presentedProposalIds", "unannouncedOfferIds", "notifiedRequestIds", "automaticSpends",
                    "endedAllowanceIds"]
        {
            state[key] = state[key] ?? .array([])
        }
        state["groups"] = eachRecord(state["groups"]) { group in
            group["createdAt"] = millisecondTimestamp(group["createdAt"])
            var limits = group["limits"]?.object ?? [:]
            for key in ["perPaymentUsd", "monthlyUsd"] {
                limits[key] = decimalString(limits[key])
            }
            group["limits"] = .object(limits)
        }
        state["journal"] = eachRecord(state["journal"]) { entry in
            entry["createdAt"] = millisecondTimestamp(entry["createdAt"])
            entry["requestId"] = backupRequestId(entry)
            // 3.2.0 wrote these as null where they were missing.
            for key in ["allowanceId", "paymentHash", "onchainAddress", "transactionId", "paymentListVersion", "previousPaymentListVersion"] {
                entry[key] = entry[key] ?? .null
            }
        }
        state["automaticSpends"] = eachRecord(state["automaticSpends"]) { $0["admittedAt"] = millisecondTimestamp($0["admittedAt"]) }
        state["lastTrustedTime"] = millisecondTimestamp(state["lastTrustedTime"])
        state["ledgerRevisionFloor"] = state["ledgerRevisionFloor"] ?? .null
        return .object(state)
    }

    static func eachRecord(_ list: JSONValue?, _ change: (inout [String: JSONValue]) -> Void) -> JSONValue {
        .array((list?.array ?? []).map { record in
            guard var fields = record.object else { return record }
            change(&fields)
            return .object(fields)
        })
    }

    static func timestamp(_ value: JSONValue) -> JSONValue {
        date(value).map { .string(BackupTimestamp.string($0)) } ?? value
    }

    /// Allowance times have milliseconds, the only fraction 3.2.0 reads there.
    static func millisecondTimestamp(_ value: JSONValue?) -> JSONValue {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return date(value).map { .string(formatter.string(from: $0)) } ?? .null
    }

    static func decimalString(_ value: JSONValue?) -> JSONValue? {
        switch value {
        case let .int(number): .string("\(number)")
        case let .double(number): .string("\(number)")
        default: value
        }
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
