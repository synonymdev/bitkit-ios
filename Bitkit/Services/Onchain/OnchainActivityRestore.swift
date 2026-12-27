import BitkitCore
import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// Writes activities of a backup that comes after the wallet's events were applied, as a repeated restore does. One
/// transaction keeps one entry: what the wallet wrote of it stays, with what only the backup knows.
struct OnchainActivityRestore: Sendable {
    /// Runs its work while no event of the wallet is applied.
    var whileNoEventIsApplied: @Sendable (_ work: @Sendable () async throws -> Void) async throws -> Void = {
        try await OnchainWalletService.shared.whileNoEventIsApplied($0)
    }

    var stored: @Sendable (_ txid: String, _ walletId: String) async throws -> OnchainActivity? = {
        try await CoreService.shared.activity.getOnchainActivityByTxId(txid: $0, walletId: $1)
    }

    /// The user took the contact off the stored activity.
    var isContactDetached: @Sendable (_ activityId: String, _ walletId: String) -> Bool = {
        CoreService.shared.activity.isContactDetached(activityId: $0, walletId: $1)
    }

    var storedTags: @Sendable (_ activityId: String, _ walletId: String) async throws -> [String] = {
        try await CoreService.shared.activity.tags(forActivity: $0, walletId: $1)
    }

    var save: @Sendable (_ activities: [Activity], _ tags: [ActivityTags]) async throws -> Void = {
        try await CoreService.shared.activity.upsertList($0)
        try await CoreService.shared.activity.upsertTags($1)
    }

    private struct Entry: Hashable {
        let walletId: String
        let activityId: String
    }

    func restore(_ activities: [Activity], tags: [ActivityTags]) async throws {
        try await whileNoEventIsApplied {
            var merged: [Activity] = []
            var storedIds: [Entry: String] = [:]
            for activity in activities {
                guard case let .onchain(restored) = activity, let stored = try await stored(restored.txId, restored.walletId) else {
                    merged.append(activity)
                    continue
                }
                storedIds[Entry(walletId: restored.walletId, activityId: restored.id)] = stored.id
                merged.append(.onchain(Self.merge(
                    restored, into: stored, keepsContactOff: isContactDetached(stored.id, stored.walletId)
                )))
            }
            var mergedTags: [ActivityTags] = []
            for entry in tags {
                guard let id = storedIds[Entry(walletId: entry.walletId, activityId: entry.activityId)] else {
                    mergedTags.append(entry)
                    continue
                }
                let kept = try await storedTags(id, entry.walletId)
                mergedTags.append(ActivityTags(
                    walletId: entry.walletId, activityId: id, tags: kept + entry.tags.filter { !kept.contains($0) }
                ))
            }
            try await save(merged, mergedTags)
        }
    }

    static func merge(_ restored: OnchainActivity, into stored: OnchainActivity, keepsContactOff: Bool) -> OnchainActivity {
        var merged = stored
        if !keepsContactOff {
            merged.contact = stored.contact ?? restored.contact
        }
        merged.seenAt = stored.seenAt ?? restored.seenAt
        merged.isTransfer = stored.isTransfer || restored.isTransfer
        merged.channelId = stored.channelId ?? restored.channelId
        merged.transferTxId = stored.transferTxId ?? restored.transferTxId
        merged.isBoosted = stored.isBoosted || restored.isBoosted
        merged.boostTxIds = stored.boostTxIds + restored.boostTxIds.filter { !stored.boostTxIds.contains($0) }
        return merged
    }
}
