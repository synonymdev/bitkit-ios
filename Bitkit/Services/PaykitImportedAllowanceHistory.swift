import Foundation

/// The allowance history another device's wallet backup carries for each identity: groups, journal and automatic payment
/// totals this device has none of. It is kept apart from this device's allowance state, so nothing here is ever paid,
/// recovered or merged as this device's own, and fills only the backup copy this device writes. Without it, a write that
/// skips the merge for a copy already seen would upload this device's empty lists over the other device's history.
struct PaykitImportedAllowanceHistory {
    private static let groups = "groups"
    private static let journal = "journal"
    private static let paidIds = "autoPaidRequestIds"
    private static let paidSats = "autoPaidSatsByAllowance"
    private static let lists = [groups, journal]
    /// The automatic payment totals and the request ids they count, always taken and written together.
    private static let totals = [paidIds, paidSats]
    /// Every field an allowance state backup writes, empty, for an identity only the other device has.
    private static let newEntry: [String: Any] = [
        groups: [], journal: [], "presentedProposalIds": [], "unannouncedOfferIds": [], "notifiedRequestIds": [],
        "lastTrustedTime": NSNull(), "ledgerRevisionFloor": NSNull(), "automaticSpends": [], "endedAllowanceIds": [],
    ]

    var load: () throws -> Data? = { try Keychain.load(key: .paykitImportedAllowanceHistory) }
    var save: (Data) throws -> Void = { try Keychain.upsert(key: .paykitImportedAllowanceHistory, data: $0) }

    /// Saves, for each field this device's own copy `local` lacks, the value of the `merged` copy when it has one; an empty
    /// one keeps the saved value, as an older app uploads empty lists. The totals then count each successful automatic
    /// payment of the saved journal not counted yet, as an iOS copy carries a journal without totals. Throws when the
    /// history can't be saved, so the merge fails rather than the next write dropping it.
    func refresh(local: Data, merged: Data) throws {
        let own = Self.allowances(in: local)
        let saved = try loadAll()
        var updated = saved
        for (identity, value) in Self.allowances(in: merged) {
            let mine = own[identity] as? [String: Any]
            var entry = saved[identity] as? [String: Any] ?? [:]
            let theirs = value as? [String: Any]
            for field in Self.lists where Self.isEmpty(mine?[field]) {
                if let list = theirs?[field], !Self.isEmpty(list) {
                    entry[field] = list
                }
            }
            if Self.hasTotals(mine) {
                Self.totals.forEach { entry.removeValue(forKey: $0) }
            } else {
                if Self.hasTotals(theirs) {
                    Self.totals.forEach { entry[$0] = theirs?[$0] }
                }
                entry = Self.withJournalTotals(entry)
            }
            if entry.isEmpty {
                updated.removeValue(forKey: identity)
            } else {
                updated[identity] = entry
            }
        }
        guard !NSDictionary(dictionary: updated).isEqual(to: saved) else { return }
        try save(JSONSerialization.data(withJSONObject: updated, options: [.sortedKeys]))
    }

    /// `wallet`, a wallet backup this device is about to write, with each allowance field this device's own copy `own` has
    /// empty set from the saved history, which holds the newest of what the merges brought, reconciled totals included.
    /// Throws when the history can't be read, so the write never drops it.
    func fillGaps(_ wallet: Data, own: Data) throws -> Data {
        let saved = try loadAll()
        guard !saved.isEmpty, var root = try JSONSerialization.jsonObject(with: wallet) as? [String: Any] else { return wallet }
        let mine = Self.allowances(in: own)
        var payments = root["paykitPaymentState"] as? [String: Any] ?? ["subscriptions": [:], "pendingProofs": []]
        var allowances = payments["allowances"] as? [String: Any] ?? [:]
        for (identity, history) in saved {
            var entry = allowances[identity] as? [String: Any] ?? Self.newEntry
            let ownEntry = mine[identity] as? [String: Any]
            let saved = history as? [String: Any] ?? [:]
            for field in Self.lists where Self.isEmpty(ownEntry?[field]) {
                if let value = saved[field] {
                    entry[field] = value
                }
            }
            if !Self.hasTotals(ownEntry), Self.hasTotals(saved) {
                Self.totals.forEach { entry[$0] = saved[$0] }
                // The saved totals count the other phone's payments; this phone's own journal adds its own, each once.
                entry = Self.withJournalTotals(entry)
            }
            allowances[identity] = entry
        }
        payments["allowances"] = allowances
        root["paykitPaymentState"] = payments
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func hasTotals(_ entry: [String: Any]?) -> Bool {
        totals.contains { !isEmpty(entry?[$0]) }
    }

    private func loadAll() throws -> [String: Any] {
        guard let data = try load() else { return [:] }
        guard let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            Logger.warn("Failed to read imported allowance history, starting over", context: "PaykitAllowance")
            return [:]
        }
        return saved
    }

    private static func allowances(in wallet: Data) -> [String: Any] {
        let root = (try? JSONSerialization.jsonObject(with: wallet)) as? [String: Any]
        return (root?["paykitPaymentState"] as? [String: Any])?["allowances"] as? [String: Any] ?? [:]
    }

    private static func withJournalTotals(_ entry: [String: Any]) -> [String: Any] {
        // Totals this build can't read, or kept without their request ids, stay as they are rather than counted twice.
        guard var counted = isEmpty(entry[paidIds]) ? [] : readableRequests(entry[paidIds]),
              var totals = isEmpty(entry[paidSats]) ? [:] : readableTotals(entry[paidSats]),
              !(counted.isEmpty && !totals.isEmpty)
        else { return entry }
        var countedKeys = Set(counted.map(requestKey))
        var changed = false
        for payment in entry[journal] as? [[String: Any]] ?? [] {
            guard payment["isAutomatic"] as? Bool == true,
                  (payment["stage"] as? String)?.lowercased() == "succeeded",
                  let request = payment["requestId"] as? [String: Any], isReadableRequest(request),
                  let counterparty = request["counterparty"] as? String,
                  let amount = sats(payment["amountSats"]),
                  isAbsentOrString(payment["allowanceId"]),
                  countedKeys.insert(requestKey(request)).inserted
            else { continue }
            counted.append(request)
            let key = PaykitAllowance.scopedId(counterparty: counterparty, allowanceId: payment["allowanceId"] as? String ?? "null")
            let previous = totals[key] ?? 0
            totals[key] = previous.addingReportingOverflow(amount).overflow ? UInt64.max : previous + amount
            changed = true
        }
        guard changed else { return entry }
        var result = entry
        result[paidIds] = counted
        result[paidSats] = totals.mapValues { NSNumber(value: $0) }
        return result
    }

    private static func readableRequests(_ value: Any?) -> [[String: Any]]? {
        guard let requests = value as? [[String: Any]], requests.allSatisfy(isReadableRequest) else { return nil }
        return requests
    }

    private static func readableTotals(_ value: Any?) -> [String: UInt64]? {
        guard let totals = value as? [String: Any] else { return nil }
        var readable: [String: UInt64] = [:]
        for (key, total) in totals {
            guard let sats = sats(total) else { return nil }
            readable[key] = sats
        }
        return readable
    }

    private static func isReadableRequest(_ request: [String: Any]) -> Bool {
        request["paymentRequestId"] is String && request["counterparty"] is String && isAbsentOrString(request["billingPeriodStartsAt"])
    }

    private static func isAbsentOrString(_ value: Any?) -> Bool {
        value == nil || value is NSNull || value is String
    }

    /// A whole, non-negative amount; a flag, fraction or negative number isn't one.
    private static func sats(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return UInt64(exactly: number)
    }

    private static func requestKey(_ request: [String: Any]) -> String {
        let counterparty = request["counterparty"] as? String ?? ""
        return [request["paymentRequestId"] as? String, PubkyPublicKeyFormat.normalized(counterparty) ?? counterparty,
                request["billingPeriodStartsAt"] as? String]
            .map { $0 ?? "" }
            .joined(separator: "\u{1F}")
    }

    private static func isEmpty(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull: true
        case let array as [Any]: array.isEmpty
        case let object as [String: Any]: object.isEmpty
        default: false
        }
    }
}
