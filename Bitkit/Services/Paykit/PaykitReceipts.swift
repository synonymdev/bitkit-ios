import Foundation

/// The receipt this wallet sent for a payment of one of its requests, as far as its delivery is known.
struct PaykitSentReceipt: Codable, Hashable {
    enum State: String, Codable {
        case sending, sent, failed
        /// Paykit keeps nothing of its delivery, so whether it was sent can't be told any more. It shows no line.
        case unknown
    }

    let msgId: String
    var state: State = .sending
    /// What the credited payment is known by: its Lightning payment hash, on-chain transaction IDs or USDT transfer ID.
    var payments: [String]?
}

/// The received payments whose receipt was sent before a restore or on Bitkit 3.2, by payment hash, transaction ID or USDT
/// transfer ID in lower case: the orders that carry their receipts don't come back with it.
struct PaykitRestoredReceipts: @unchecked Sendable {
    var defaults: UserDefaults = .standard
    var orders: PaykitSentRequestStoring = PaykitSentRequestFile.live
    static let key = "paykitRestoredReceipts"

    func load() -> [String] {
        defaults.stringArray(forKey: Self.key) ?? []
    }

    /// Every payment whose receipt was sent, for the wallet backup: the restored ones and those of `orders`.
    func all(with orders: [PaykitSentRequest]) -> [String] {
        Set(load()).union(Self.sent(of: orders)).sorted()
    }

    /// The payments of `orders` whose receipt was sent.
    static func sent(of orders: [PaykitSentRequest]) -> Set<String> {
        Set(PaykitReceipts.states(of: orders).filter { $0.value == .sent }.keys)
    }

    /// Adds a backup's payments, or those of 3.2. A receipt this wallet still holds itself shows its own state.
    func restore(_ payments: [String]) {
        let here = Set(load())
        let all = here.union(payments.map { $0.lowercased() })
        guard all != here else { return }
        defaults.set(all.sorted(), forKey: Self.key)
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
    }
}

/// The receipts of received payments, for the line their activity shows.
@Observable @MainActor
final class PaykitReceipts {
    static let shared = PaykitReceipts()

    /// By payment hash, transaction ID or USDT transfer ID, in lower case.
    private(set) var states: [String: PaykitSentReceipt.State] = [:]

    private let restored: PaykitRestoredReceipts
    private let isUIEnabled: () -> Bool

    init(restored: PaykitRestoredReceipts = PaykitRestoredReceipts(), isUIEnabled: @escaping () -> Bool = { PaykitFeatureFlags.isUIEnabled }) {
        self.restored = restored
        self.isUIEnabled = isUIEnabled
    }

    /// Nil while Paykit is switched off. A view that reads it follows the switch.
    func state(_ payment: String) -> PaykitSentReceipt.State? {
        isUIEnabled() ? states[payment.lowercased()] : nil
    }

    /// Reads the receipts, and again at each change until cancelled.
    func follow() async {
        let changes = NotificationCenter.default.notifications(named: PaykitWalletRequests.changedNotification)
        await load()
        for await _ in changes {
            await load()
        }
    }

    func load() async {
        let restored = restored
        let loaded = await Task.detached {
            (try? restored.orders.load()).map { orders in
                Dictionary(uniqueKeysWithValues: restored.load().map { ($0, .sent) })
                    .merging(Self.states(of: orders)) { restored, here in here == .sending ? restored : here }
            }
        }.value
        guard let loaded, loaded != states else { return }
        states = loaded
    }

    nonisolated static func states(of orders: [PaykitSentRequest]) -> [String: PaykitSentReceipt.State] {
        var states: [String: PaykitSentReceipt.State] = [:]
        for order in orders {
            let credited = order.receiptState == nil ? [] : [order.receipt].compactMap(\.self)
            for receipt in credited + (order.periodReceipts ?? []) where receipt.state != .unknown {
                for payment in receipt.payments ?? [] {
                    // One that was sent stays so beside a receipt still on its way.
                    if states[payment.lowercased()] != .sent || receipt.state != .sending {
                        states[payment.lowercased()] = receipt.state
                    }
                }
            }
        }
        return states
    }
}
