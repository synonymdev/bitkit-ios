import Foundation

/// A sent request as the wallet backup keeps it. Paykit tells the rest again, by the request's hash.
struct PaykitBackedUpRequest: Codable, Equatable {
    let payer: String
    let sats: UInt64
    /// Its price when it is in US dollars, in cents.
    let usdCents: UInt64?
    /// What it takes in USDT, in atomic units: its price when it is neither in bitcoin nor in dollars.
    let usdtUnits: UInt64?
    let note: String
    /// This and the times below are in Unix milliseconds.
    let createdAt: UInt64
    let expiresAt: UInt64?
    let invoice: String?
    let address: String?
    let requestHash: String?
    let status: PaykitSentRequest.Status
    let paidAt: UInt64?
    /// How that payment arrived.
    let paidWith: PaykitMethodAttempt.Rail?
    let usdtReceived: UsdtReceived?
    /// The receipt the payer has for its payment, or may have. Without a copy of its store Paykit knows of none after a restore.
    let receipt: Receipt?

    struct UsdtReceived: Codable, Equatable {
        let transfer: String
        let units: UInt64
        let receivedAt: UInt64
    }

    struct Receipt: Codable, Equatable {
        let msgId: String
        /// What the payment is known by: its Lightning payment hash, on-chain transaction IDs or USDT transfer ID.
        let payments: [String]
        /// True once Paykit kept nothing of its delivery, so nobody can tell whether it was sent. Nil for a sent one.
        var deliveryUnknown: Bool?
    }

    /// Nil while its send may still turn out to have failed, which takes the request out of the list again, and for a
    /// subscription, which would come back as a one-time request: Paykit's record has all of it.
    init?(_ order: PaykitSentRequest) {
        guard !order.isSendUnclear, order.frequency == nil else { return nil }
        payer = order.payer
        sats = order.sats
        usdCents = order.usdCents
        usdtUnits = order.usdtUnits
        note = order.note
        createdAt = Self.milliseconds(order.createdAt)
        expiresAt = order.expiresAt.flatMap { UInt64(exactly: ($0.timeIntervalSince1970 * 1000).rounded()) }
        invoice = order.invoice
        address = order.address
        requestHash = order.requestHash?.hex
        status = order.status
        paidAt = order.paidAtMs
        paidWith = order.paidWith
        usdtReceived = order.usdtReceived.map { UsdtReceived(transfer: $0.transfer, units: $0.units, receivedAt: $0.receivedAtMs) }
        // One on its way, or failed, is asked for again after a restore.
        receipt = order.receipt.flatMap { receipt in
            guard receipt.state == .sent || receipt.state == .unknown else { return nil }
            return receipt.payments.map {
                Receipt(msgId: receipt.msgId, payments: $0, deliveryUnknown: receipt.state == .unknown ? true : nil)
            }
        }
    }

    var transfer: PaykitUsdtReceived? {
        usdtReceived.map { PaykitUsdtReceived(transfer: $0.transfer, units: $0.units, receivedAtMs: $0.receivedAt) }
    }

    /// Nil for a request priced in something this version can't show. Where the backups of two phones were merged, the receipt can
    /// come from another one than the status and the USDT transfer. It says that the request is paid, and by which payment.
    func order(id: UUID) -> PaykitSentRequest? {
        guard sats > 0 || usdCents != nil || usdtUnits != nil else { return nil }
        let usdtReceived = usdtReceived.flatMap { receipt?.payments.contains($0.transfer) == false ? nil : $0 }
        return PaykitSentRequest(
            id: id, payer: payer, sats: sats, note: note, createdAt: Self.date(createdAt), expiresAt: expiresAt.map(Self.date),
            invoice: invoice, address: address, requestHash: requestHash?.hexaData, status: receipt == nil ? status : .paid,
            usdtUnits: usdtUnits, usdCents: usdCents,
            usdtReceived: usdtReceived.map { PaykitUsdtReceived(transfer: $0.transfer, units: $0.units, receivedAtMs: $0.receivedAt) },
            paidAtMs: paidAt, paidWith: paidWith,
            receipt: receipt.map {
                PaykitSentReceipt(msgId: $0.msgId, state: $0.deliveryUnknown == true ? .unknown : .sent, payments: $0.payments)
            }
        )
    }

    private static func milliseconds(_ date: Date) -> UInt64 {
        // A damaged backup can hold a time outside the range.
        UInt64(exactly: (date.timeIntervalSince1970 * 1000).rounded()) ?? 0
    }

    private static func date(_ milliseconds: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
    }
}

/// The records this device keeps beside Paykit that the wallet backup carries: whom USDT transfers went to, the payments
/// whose receipt was sent, and the sent requests. Paykit's own restore brings none of them back.
struct PaykitBackedUpRecords {
    private static let context = "PaykitBackedUpRecords"

    var saved: PaykitWalletBackupStore = .keychain
    var usdtContacts: PaykitUsdtContacts = .live
    var receipts = PaykitRestoredReceipts()
    var identity: () throws -> Data? = PaykitBackedUpRecords.enrolledIdentity
    var restoreRequests: ([PaykitSentRequest], [PaykitUsdtReceived]) throws -> Void = {
        try PaykitWalletRequests.shared.restore($0, transfers: $1)
    }

    /// Whose requests and USDT contacts this device writes: they belong to the identity enrolled here, not to the one signed in.
    static func enrolledIdentity() throws -> Data? {
        try KeychainPaykitEnrollmentStateStore().load()?.identity.map(PaykitWalletContacts.peer)
    }

    /// What the next wallet backup carries: the records as they are now, with what an earlier or another device's backup has
    /// beyond them. Throws when they can't be read now, so an upload never takes that for none.
    func snapshot() throws -> PaykitWalletBackup {
        var backup = try own()
        try backup.add(saved.current())
        return backup
    }

    /// Keeps the records for the wallet backup before the store they are next to is removed. Without an enrollment nothing
    /// says whose they are.
    func keep() throws {
        guard try enrolled() != nil else { return }
        let own = try own()
        try saved.update { backup in
            var all = own
            all.add(backup)
            backup = all
        }
    }

    /// Adds what the wallet backup brought to this device's records; what is there already stays.
    func restore() throws {
        try restorePayments()
        guard let identity = try enrolled() else { return }
        let backedUp = try saved.current().sentRequests(of: identity).compactMap { id, request in
            Self.decoded(request).map { (id: id, request: $0) }
        }
        try restoreRequests(
            backedUp.compactMap { backedUp in UUID(uuidString: backedUp.id).flatMap { backedUp.request.order(id: $0) } },
            backedUp.compactMap(\.request.transfer)
        )
    }

    /// The part of `restore` that needs no open Paykit wallet: whom USDT transfers went to and whose receipt was sent.
    func restorePayments() throws {
        let backup = try saved.current()
        usdtContacts.restore(backup.usdtContacts)
        receipts.restore(backup.receipts)
    }

    /// Whether the wallet backup of these orders differs.
    static func isChanged(from saved: [PaykitSentRequest], to current: [PaykitSentRequest]) -> Bool {
        saved != current && (
            requests(saved) != requests(current) || PaykitRestoredReceipts.sent(of: saved) != PaykitRestoredReceipts.sent(of: current)
        )
    }

    /// Throws, and the backup is made again, when another identity took the store over meanwhile: nothing tells then whose
    /// requests were read.
    private func own() throws -> PaykitWalletBackup {
        let identity = try enrolled()
        let orders = try Self.decoded("sent requests") { try receipts.orders.load() } ?? []
        let backup = try PaykitWalletBackup(
            usdtContacts: usdtContacts.all(), receipts: receipts.all(with: orders),
            sentRequests: JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(Self.requests(orders))),
            identity: identity
        )
        guard try enrolled() == identity else { throw WalletBackupSnapshotError.changed }
        return backup
    }

    private func enrolled() throws -> Data? {
        try Self.decoded("enrollment", identity) ?? nil
    }

    /// Nil when what `read` found can't be decoded, which no later try changes: the wallet backup goes without that part
    /// alone. Any other error is thrown, as the next try may read it.
    private static func decoded<T>(_ part: String, _ read: () throws -> T) throws -> T? {
        do {
            return try read()
        } catch is DecodingError {
            Logger.warn("The wallet backup leaves out the Paykit \(part), which can't be decoded", context: context)
            return nil
        }
    }

    /// By ID, in lower case as bitkit-android writes it.
    private static func requests(_ orders: [PaykitSentRequest]) -> [String: PaykitBackedUpRequest] {
        orders.reduce(into: [:]) { $0[$1.id.uuidString.lowercased()] = PaykitBackedUpRequest($1) }
    }

    private static func decoded(_ request: JSONValue) -> PaykitBackedUpRequest? {
        do {
            return try JSONDecoder().decode(PaykitBackedUpRequest.self, from: JSONEncoder().encode(request))
        } catch {
            Logger.warn("A backed up Paykit request can't be read: \(PaykitWalletService.describe(error))", context: context)
            return nil
        }
    }
}
