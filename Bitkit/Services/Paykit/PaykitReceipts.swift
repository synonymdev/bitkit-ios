import Foundation
import os
import Paykit

/// How far the receipt for a received payment got: queued, accepted by the payer's inbox, or given up.
enum PaykitReceiptStatus: Equatable {
    case sending
    case sent
    case failed

    init?(_ delivery: MessageDelivery?) {
        switch delivery {
        case .accepted: self = .sent
        case .failed: self = .failed
        case .kept, .queued, .waitingForAdmission, .certificateNotCurrent, .other: self = .sending
        // No entry once delivery retention ends or after a restore: nothing to show.
        case nil: return nil
        }
    }
}

/// The received payment the last verification named, so the receipt `confirmPayment` issues for it is shown on that
/// payment. Paykit verifies inside `confirmPayment`, and credits run one at a time after each receive.
final class PaykitVerifiedPayment: Sendable {
    static let shared = PaykitVerifiedPayment()

    private let last = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// A Lightning payment hash, an on-chain txid or a USDT transfer ID.
    func record(_ paymentId: String) {
        last.withLock { $0 = paymentId.lowercased() }
    }

    func take() -> String? {
        last.withLock { last in
            defer { last = nil }
            return last
        }
    }
}

/// What the requests host tells the receipts: the receipt `confirmPayment` issued for a payment, and the deliveries to
/// read after each receive.
struct PaykitReceiptTracking: Sendable {
    /// Shown unless `isCurrent`, read on the main actor with the receipt, says the identity left meanwhile.
    var issued: @Sendable (_ paymentId: String, _ messageId: String, _ isCurrent: @escaping @Sendable () -> Bool) async -> Void
    var refresh: @Sendable (_ delivery: @escaping @Sendable (String) async throws -> MessageDelivery?) async -> Void

    static let live = PaykitReceiptTracking(
        issued: { paymentId, messageId, isCurrent in
            await MainActor.run {
                guard isCurrent() else { return }
                PaykitReceipts.shared.issued(paymentId: paymentId, messageId: messageId)
            }
        },
        refresh: { delivery in await PaykitReceipts.shared.refresh(delivery: delivery) }
    )
}

/// The receipts this wallet issued as payee, by the received payment they confirm, with their delivery status for the
/// activity row and the received sheet.
@MainActor @Observable
final class PaykitReceipts {
    static let shared = PaykitReceipts()
    static let storeKey = "paykitReceiptMessages"

    private(set) var statuses: [String: PaykitReceiptStatus] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    /// Counts the identities forgotten, so a delivery read across a sign-out or wipe writes nothing back.
    @ObservationIgnored private var forgets = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private var messages: [String: String] {
        get { defaults.dictionary(forKey: Self.storeKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.storeKey) }
    }

    func issued(paymentId: String, messageId: String) {
        messages[paymentId.lowercased()] = messageId
        statuses[paymentId.lowercased()] = .sending
    }

    /// Reads each receipt's delivery until the payer's inbox accepted it or it was given up. One Paykit no longer keeps
    /// is dropped, as its line would never change again.
    func refresh(delivery: @Sendable (String) async throws -> MessageDelivery?) async {
        let started = forgets
        for (paymentId, messageId) in messages where ![.sent, .failed].contains(statuses[paymentId]) {
            // A feed cancelled as the wallet closes reads no more: Paykit calls ignore cancellation.
            guard !Task.isCancelled else { return }
            do {
                let status = try await PaykitReceiptStatus(delivery(messageId))
                guard forgets == started else { return }
                if let status {
                    statuses[paymentId] = status
                } else {
                    messages[paymentId] = nil
                    statuses[paymentId] = nil
                }
            } catch is CancellationError, WalletError.Closed {
                return
            } catch {
                guard forgets == started else { return }
                Logger.warn("Paykit receipt delivery not read: \(PaykitWalletService.describe(error))", context: "PaykitReceipts")
            }
        }
    }

    /// The identity's receipts go with it.
    func forget() {
        forgets += 1
        defaults.removeObject(forKey: Self.storeKey)
        statuses = [:]
    }
}
