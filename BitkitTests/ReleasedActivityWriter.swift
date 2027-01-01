@testable import Bitkit
import BitkitCore
import Foundation

/// The activities of on-chain payments as release 3.2.x stored them, when ldk-node was the on-chain wallet.
///
/// This is a frozen copy of what those versions left in the databases of users, so that tests can check what an update
/// finds. It must not follow changes of the app. Left out: the search for a channel, a contact and an address of an
/// earlier index, for which the fixtures have none.
///
/// It differs from the released code in two cases no test reaches: that looked for the address in the metadata saved for
/// a receive request before it took the shown address, and it hid a replaced payment also when the replacement had no
/// activity yet.
struct ReleasedActivityWriter {
    /// What the app read from the payment that ldk-node had for a transaction.
    struct Payment {
        let id: String
        let txid: String
        let isOutbound: Bool
        let amountSats: UInt64
        let feeSats: UInt64
        let confirmedAt: UInt64?
        let updatedAt: UInt64
    }

    func store(_ payment: Payment) async throws {
        let txid = payment.txid
        try await Bitkit.ServiceQueue.background(.core) {
            var existing: OnchainActivity?
            if case let .onchain(found) = try getActivityById(walletId: Bitkit.WalletScope.default, activityId: payment.id) {
                existing = found
            }
            existing = try existing ?? BitkitCore.getActivityByTxId(walletId: Bitkit.WalletScope.default, txId: txid)

            let blockTime = payment.confirmedAt
            let updatedAt = payment.updatedAt
            if let existing, (existing.updatedAt ?? 0) > updatedAt, existing.confirmed == (blockTime != nil),
               !(existing.contact == nil && !payment.isOutbound)
            {
                return
            }

            var receivingAddress: String?
            if !payment.isOutbound, let shown = UserDefaults.standard.string(forKey: "onchainAddress"),
               let details = try BitkitCore.getTransactionDetails(walletId: Bitkit.WalletScope.default, txId: txid),
               details.outputs.contains(where: { $0.scriptpubkeyAddress == shown })
            {
                receivingAddress = shown
            }
            let timestamp = existing?.timestamp ?? updatedAt
            try BitkitCore.upsertOnchainActivityPreservingFeeRate(activity: OnchainActivity(
                walletId: Bitkit.WalletScope.default,
                id: existing?.id ?? payment.id,
                txType: payment.isOutbound ? .sent : .received,
                txId: txid,
                value: max(existing?.value ?? 0, payment.amountSats),
                fee: payment.feeSats,
                feeRate: existing?.feeRate ?? 1,
                address: receivingAddress ?? existing?.address ?? "Loading...",
                confirmed: blockTime != nil,
                timestamp: blockTime.map { min($0, timestamp) } ?? timestamp,
                isBoosted: existing?.isBoosted ?? false,
                boostTxIds: existing?.boostTxIds ?? [],
                isTransfer: existing?.isTransfer ?? false,
                doesExist: blockTime != nil ? true : existing?.doesExist ?? true,
                confirmTimestamp: blockTime,
                channelId: existing?.channelId,
                transferTxId: existing?.transferTxId,
                contact: existing?.contact,
                createdAt: updatedAt,
                updatedAt: updatedAt,
                seenAt: existing?.seenAt
            ))
        }
    }

    /// What the replacement event of ldk-node changed: the replaced payment is hidden, and the replacement takes its
    /// link, contact and tags.
    func replace(_ txid: String, by replacementTxid: String) async throws {
        let activity = Bitkit.CoreService.shared.activity
        let now = UInt64(Date().timeIntervalSince1970)
        guard var replaced = try await activity.getOnchainActivityByTxId(txid: txid),
              var replacement = try await activity.getOnchainActivityByTxId(txid: replacementTxid)
        else { return }
        let contact = replaced.contact
        replaced.doesExist = false
        replaced.isBoosted = false
        replaced.updatedAt = now
        replacement.boostTxIds.append(txid)
        replacement.isBoosted = true
        replacement.contact = replacement.contact ?? contact
        replacement.updatedAt = now
        let rows = [replaced, replacement]
        try await Bitkit.ServiceQueue.background(.core) {
            for row in rows {
                try BitkitCore.upsertOnchainActivityPreservingFeeRate(activity: row)
            }
        }
        let tags = try await activity.tags(forActivity: replaced.id)
        if !tags.isEmpty {
            try await activity.appendTags(toActivity: replacement.id, tags)
        }
    }
}
