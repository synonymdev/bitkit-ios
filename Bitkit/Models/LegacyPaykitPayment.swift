import BitkitCore
import CryptoKit
import Foundation
import Paykit

/// A payment made or received through Paykit v0.1 on Bitkit 3.2, as the requests' history shows it.
struct LegacyPaykitPayment: Equatable, Identifiable {
    enum Kind: String {
        case paid
        /// Bitkit 3.2 never learned whether it went through.
        case pending
        case received
        /// Kept, so an older copy that calls it pending doesn't bring it back. The history leaves it out.
        case failed
    }

    /// The payment attempt's or the receipt's.
    let id: String
    let contact: String
    let amount: Amount
    /// Unix milliseconds.
    let at: Int64
    let kind: Kind
    /// What the payee wrote it is for, or the name of the subscription.
    var note = ""
    /// Whether an Allowance paid it without asking.
    var isAutoPaid = false
    /// For a paid one, the ID of its request, with both ends of the period for one of a subscription.
    var paidFor = ""

    var date: Date {
        Date(timeIntervalSince1970: Double(at) / 1000)
    }
}

/// What Bitkit 3.2 kept for one identity, as the import takes it over. Both apps save it the same way.
struct LegacyPaykitImportState: Codable {
    /// The contacts' names by their public keys, empty for one without a name.
    var contacts: [String: String] = [:]
    var blocked: [String] = []
    /// By their IDs, as `LegacyPaykitPayment` writes them.
    var payments: [String: JSONValue] = [:]
    /// Whether a subscription was still running when this was read.
    var hadSubscription = false
}

extension LegacyPaykitPayment {
    /// Reads what `json` wrote; nil for a payment this version doesn't know.
    init?(id: String, json: JSONValue) {
        guard let fields = json.object, let contact = fields["contact"]?.string, let value = fields["value"]?.string,
              let asset = fields["asset"]?.string, case let .int(at) = fields["at"],
              let kind = fields["kind"]?.string.flatMap(Kind.init)
        else { return nil }
        self.init(
            id: id, contact: contact, amount: Amount(asset: asset, value: value), at: at, kind: kind, note: fields["note"]?.string ?? "",
            isAutoPaid: fields["isAutoPaid"] == .bool(true), paidFor: fields["paidFor"]?.string ?? ""
        )
    }

    var json: JSONValue {
        var fields: [String: JSONValue] = [
            "contact": .string(contact), "value": .string(amount.value), "asset": .string(amount.asset), "at": .int(at),
            "kind": .string(kind.rawValue),
        ]
        if !note.isEmpty {
            fields["note"] = .string(note)
        }
        if isAutoPaid {
            fields["isAutoPaid"] = .bool(true)
        }
        if !paidFor.isEmpty {
            fields["paidFor"] = .string(paidFor)
        }
        return .object(fields)
    }

    /// The payments of the old state: each attempt, each receipt made here, and each receipt a payee sent for a payment without
    /// an attempt that didn't fail. A payee's receipt also tells that an unresolved attempt went through. One beside an
    /// attempt that succeeded for the same is left out.
    static func payments(in old: LegacyPaykitBackup) -> [LegacyPaykitPayment] {
        let failed = old.paymentAttempts.filter { $0.outcome == .failed }
        let succeeded = Set(old.paymentAttempts.filter { $0.outcome == .succeeded }.map(Occasion.init))
        let attempts = old.paymentAttempts.filter { $0.outcome == .succeeded || $0.outcome == .unresolved && !succeeded.contains(Occasion($0)) }
        let attempted = Set(attempts.map(Occasion.init))
        let receipted = Set(old.receipts.filter { !$0.preparedLocally }.compactMap(Occasion.init))
        func payment(_ attempt: LegacyPaykitPaymentAttempt, _ kind: Kind) -> Self? {
            Self(
                id: attempt.attemptId, publicKey: attempt.counterparty, value: attempt.amount, asset: attempt.asset, at: attempt.admittedAt,
                kind: kind, note: attempt.note, isAutoPaid: attempt.isAutomatic && kind == .paid,
                paidFor: paidFor(attempt.paymentRequestId, attempt.periodStartsAt, attempt.periodEndsAt)
            )
        }
        return attempts.compactMap {
            payment($0, $0.outcome == .succeeded || receipted.contains(Occasion($0)) ? .paid : .pending)
        } + old.receipts.filter { $0.preparedLocally || Occasion($0).map { !attempted.contains($0) } ?? true }.compactMap {
            Self(
                id: $0.receiptId, publicKey: $0.counterparty, value: $0.amount, asset: $0.asset, at: $0.recordedAt,
                kind: $0.preparedLocally ? .received : .paid, note: $0.note,
                paidFor: paidFor($0.paymentRequestId, $0.periodStartsAt, $0.periodEndsAt)
            )
        } + failed.compactMap { payment($0, .failed) }
    }

    /// What 3.2 made the ID of a receipt it sent from, but for the payment, which it kept nowhere: the payer, the request and
    /// the start of the subscription's period.
    static func occasionKey(of receipt: LegacyPaykitReceipt) -> String {
        [PubkyPublicKeyFormat.normalized(receipt.counterparty) ?? "", receipt.paymentRequestId ?? "", receipt.periodStartsAt ?? ""]
            .joined(separator: "|")
    }

    /// Those of `received`, each a payment hash, transaction ID or USDT transfer ID, that `receipts` are for, by the receipt's
    /// ID. `receipts` has each one's `occasionKey` by its ID.
    static func payments(in received: Set<String>, with receipts: [String: String]) -> [String: String] {
        receipts.reduce(into: [:]) { found, receipt in
            found[receipt.key] = received.first { receiptId(of: receipt.value, for: $0) == receipt.key }
        }
    }

    private static func receiptId(of occasionKey: String, for payment: String) -> String {
        let seed = "bitkit-receipt|\(occasionKey)|\(payment.lowercased())"
        var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x40
        bytes[8] = bytes[8] & 0x3F | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString.lowercased()
    }

    /// Has both ends of a period in Unix milliseconds, as one moment can be written in several ways.
    private static func paidFor(_ requestId: String?, _ startsAt: String?, _ endsAt: String?) -> String {
        guard let requestId else { return "" }
        let ends = [startsAt, endsAt].compactMap { $0 }.map { milliseconds($0).map { String($0) } ?? $0 }
        return ([requestId] + ends).joined(separator: "|")
    }

    /// Through whole microseconds, as a `Date` can hold a millisecond as a hair less.
    private static func milliseconds(_ timestamp: String) -> Int64? {
        BackupTimestamp.date(timestamp).map { Int64(($0.timeIntervalSince1970 * 1_000_000).rounded()) / 1000 }
    }

    private init?(
        id: String, publicKey: String, value: String?, asset: String?, at timestamp: String, kind: Kind, note: String?, isAutoPaid: Bool = false,
        paidFor: String
    ) {
        guard let contact = PubkyPublicKeyFormat.normalized(publicKey), let value, let asset, let at = Self.milliseconds(timestamp)
        else { return nil }
        self.init(
            id: id, contact: contact, amount: Amount(asset: asset, value: value), at: at, kind: kind, note: note ?? "", isAutoPaid: isAutoPaid,
            paidFor: kind == .paid ? paidFor : ""
        )
    }

    /// What one payment is for: a request, or one period of a subscription.
    private struct Occasion: Hashable {
        let counterparty: String
        let requestId: String
        let startsAt: Date?

        init(_ attempt: LegacyPaykitPaymentAttempt) {
            counterparty = attempt.counterparty
            requestId = attempt.paymentRequestId
            startsAt = attempt.periodStartsAt.flatMap(BackupTimestamp.date)
        }

        init?(_ receipt: LegacyPaykitReceipt) {
            guard let requestId = receipt.paymentRequestId else { return nil }
            counterparty = receipt.counterparty
            self.requestId = requestId
            startsAt = receipt.periodStartsAt.flatMap(BackupTimestamp.date)
        }
    }
}
