import BitkitCore
import Foundation

/// Merges a backup copy that another device on the same wallet stored into this device's own data, without replacing
/// anything here, so two devices writing one wallet's backup keep each other's tags, notes and activities.
enum BackupMerge {
    /// Adds the stored entries missing here, and adds the stored tags to an entry both hold. Returns whether anything
    /// changed, and, for each stored row whose tags went into a row under another payment id for the same receive
    /// address, that row's `<walletId>/<paymentId>` keyed by the stored row's. Tags for an activity this device already
    /// holds go onto the activity itself: a hardware activity's because the backup takes an activity's tags over its
    /// stored row, a main-wallet one's because Core drops a row once its payment arrives.
    static func mergeTagMetadata(
        _ stored: [BitkitCore.PreActivityMetadata],
        activity: ActivityService
    ) async throws -> (changed: Bool, folded: [String: String]) {
        var changed = false
        var rows: [BitkitCore.PreActivityMetadata] = []
        let stored = withoutBlankTags(stored)
        for remote in stored {
            guard remote.walletId != WalletScope.default,
                  let activityId = try await hardwareActivityId(for: remote, activity: activity)
            else {
                rows.append(remote)
                continue
            }
            let own = try await activity.tags(forActivity: activityId, walletId: remote.walletId)
            let added = remote.tags.filter { !own.contains($0) }
            guard !added.isEmpty else { continue }
            try await activity.appendTags(toActivity: activityId, added, walletId: remote.walletId)
            changed = true
        }
        var folded: [String: String] = [:]
        let merged = try await activity.mergePreActivityMetadata {
            try mergedTagMetadata(stored: rows, local: $0, applyToActivity: $1, onFolded: { row, into in
                folded[row.walletId + "/" + row.paymentId] = into.walletId + "/" + into.paymentId
            })
        }
        return (changed || merged, folded)
    }

    /// Adds the stored activities missing here, gives a Lightning activity without a note the stored note, keeps a USDT
    /// send's settled delivery over one still pending here, and adds the stored tags and closed channels. Returns
    /// whether anything changed. An on-chain activity whose transaction this
    /// device already holds under another id (bitkit-android keys sends by payment id) is left out, and its tags move to
    /// the id this device uses.
    static func mergeActivities(_ stored: ActivityBackupV1, activity: ActivityService) async throws -> Bool {
        let local = try await activity.get()
        let localIds = Set(local.map(scopedId))
        let localIdByTx = Dictionary(local.compactMap { activity in scopedTxId(activity).map { ($0, rawId(activity)) } },
                                     uniquingKeysWith: { first, _ in first })
        let localIdByStoredId = Dictionary(stored.activities.compactMap { remote -> (String, String)? in
            guard let localId = scopedTxId(remote).flatMap({ localIdByTx[$0] }), localId != rawId(remote) else { return nil }
            return (scopedId(remote), localId)
        }, uniquingKeysWith: { first, _ in first })
        let missing = stored.activities.filter {
            !localIds.contains(scopedId($0)) && localIdByStoredId[scopedId($0)] == nil
        }
        let notes = notedActivities(stored: stored.activities, local: local)
        let localTags = try await activity.getAllActivitiesTags()
        let known = localIds.union(missing.map(scopedId))
        let storedTags = stored.activityTags.map { entry in
            localIdByStoredId["\(entry.walletId):\(entry.activityId)"]
                .map { ActivityTags(walletId: entry.walletId, activityId: $0, tags: entry.tags) } ?? entry
        }
        let tags = missingTags(stored: storedTags, local: localTags)
            .filter { known.contains("\($0.walletId):\($0.activityId)") }
        let localChannels = try await Set(activity.closedChannels().map(\.channelId))
        let channels = stored.closedChannels.filter { !localChannels.contains($0.channelId) }

        if !missing.isEmpty {
            try await activity.insertMissing(missing)
        }
        if !tags.isEmpty {
            try await activity.upsertTags(tags)
            activity.notifyActivitiesChanged()
        }
        if !channels.isEmpty {
            try await activity.upsertClosedChannelList(channels)
        }
        var noted = false
        // A payment sync can store a missing activity first, so its stored note is offered too.
        for note in notes + missing {
            guard case let .lightning(storedNote) = note else { continue }
            if try await activity.setStoredNoteIfEmpty(id: storedNote.id, walletId: storedNote.walletId, note: storedNote.message) {
                noted = true
            }
        }
        var settled = false
        // A payment sync can store a missing USDT send pending first, so its settled delivery is offered too.
        for delivery in settledDeliveries(stored: stored.activities, local: local) + missingDeliveries(missing) {
            if try await activity.setStoredSettledUsdtDelivery(delivery) {
                settled = true
            }
        }
        return !missing.isEmpty || !tags.isEmpty || !channels.isEmpty || noted || settled
    }

    /// The stored USDT sends from Spending whose settled delivery this device holds as still pending.
    static func settledDeliveries(stored: [Activity], local: [Activity]) -> [LightningActivity] {
        let own = Dictionary(local.map { (scopedId($0), $0) }, uniquingKeysWith: { first, _ in first })
        return stored.compactMap { remote in
            guard case let .lightning(storedLightning) = remote,
                  case let .lightning(ownLightning) = own[scopedId(remote)],
                  ActivityService.settledUsdtDelivery(stored: storedLightning, over: ownLightning) != nil
            else { return nil }
            return storedLightning
        }
    }

    /// The missing stored Lightning activities with a cross-chain delivery, which the core queue checks against the row
    /// a payment sync may have stored meanwhile.
    static func missingDeliveries(_ missing: [Activity]) -> [LightningActivity] {
        missing.compactMap { remote in
            guard case let .lightning(storedLightning) = remote, storedLightning.crossChain != nil else { return nil }
            return storedLightning
        }
    }

    /// Core puts a pending row's tags onto its payment as is, and older Android builds stored empty tags, so blank tags
    /// go before a stored row is kept, applied or restored.
    static func withoutBlankTags(_ rows: [BitkitCore.PreActivityMetadata]) -> [BitkitCore.PreActivityMetadata] {
        rows.map { row in
            var row = row
            row.tags = row.tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return row
        }
    }

    static func mergedTagMetadata(
        stored: [BitkitCore.PreActivityMetadata],
        local: [BitkitCore.PreActivityMetadata],
        applyToActivity: (BitkitCore.PreActivityMetadata) throws -> Bool = { _ in false },
        onFolded: (_ row: BitkitCore.PreActivityMetadata, _ into: BitkitCore.PreActivityMetadata) -> Void = { _, _ in }
    ) rethrows -> [BitkitCore.PreActivityMetadata] {
        let own = Dictionary(local.map { (metadataKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        // Core keeps one receive row per address and replaces it on upsert, and both devices hand out the same next
        // address, so a stored row for an address this device also holds adds its tags to the local row.
        let ownByAddress = Dictionary(local.compactMap { row in receiveAddressKey(row).map { ($0, row) } },
                                      uniquingKeysWith: { first, _ in first })
        let rows = try stored.compactMap { remote -> BitkitCore.PreActivityMetadata? in
            let byId = own[metadataKey(remote)]
            // Core deletes a row once its tags move onto the activity, so a row whose activity is here goes onto it
            // instead of coming back as a row, even when this device holds a row for the same address.
            if byId == nil, try applyToActivity(remote) {
                return nil
            }
            guard var entry = byId ?? receiveAddressKey(remote).flatMap({ ownByAddress[$0] }) else { return remote }
            if entry.paymentId != remote.paymentId {
                onFolded(remote, entry)
            }
            let added = remote.tags.filter { !entry.tags.contains($0) }
            guard !added.isEmpty else { return nil }
            entry.tags += added
            return entry
        }
        // Rows for one receive address would replace each other in Core, so they go in as one row with every tag.
        var folded: [BitkitCore.PreActivityMetadata] = []
        var indexByKey: [String: Int] = [:]
        for row in rows {
            let key = receiveAddressKey(row) ?? metadataKey(row)
            guard let index = indexByKey[key] else {
                indexByKey[key] = folded.count
                folded.append(row)
                continue
            }
            if row.paymentId != folded[index].paymentId {
                onFolded(row, folded[index])
            }
            folded[index].tags += row.tags.filter { !folded[index].tags.contains($0) }
        }
        return folded
    }

    static func missingTags(stored: [ActivityTags], local: [ActivityTags]) -> [ActivityTags] {
        let own = Set(local.flatMap { entry in entry.tags.map { "\(entry.walletId):\(entry.activityId):\($0)" } })
        return stored.filter { entry in
            entry.tags.contains { !own.contains("\(entry.walletId):\(entry.activityId):\($0)") }
        }
    }

    static func notedActivities(stored: [Activity], local: [Activity]) -> [Activity] {
        let own = Dictionary(local.map { (scopedId($0), $0) }, uniquingKeysWith: { first, _ in first })
        return stored.compactMap { remote in
            guard case let .lightning(storedLightning) = remote,
                  case var .lightning(ownLightning) = own[scopedId(remote)],
                  ActivityService.takesStoredNote(storedLightning.message, over: ownLightning.message)
            else { return nil }
            ownLightning.message = storedLightning.message
            return .lightning(ownLightning)
        }
    }

    private static func metadataKey(_ metadata: BitkitCore.PreActivityMetadata) -> String {
        "\(metadata.walletId):\(metadata.paymentId)"
    }

    /// Only main-wallet receive rows share a key by address: the device holding a hardware wallet's activities sends a
    /// row for each of them, so joining two hardware rows would only put one payment's tags on another.
    private static func receiveAddressKey(_ metadata: BitkitCore.PreActivityMetadata) -> String? {
        guard metadata.walletId == WalletScope.default, metadata.isReceive, let address = metadata.address,
              !address.isEmpty
        else { return nil }
        return "\(metadata.walletId):\(address)"
    }

    private static func hardwareActivityId(
        for metadata: BitkitCore.PreActivityMetadata,
        activity: ActivityService
    ) async throws -> String? {
        if metadata.isReceive {
            return try await activity.getActivity(id: metadata.paymentId, walletId: metadata.walletId) == nil ? nil : metadata.paymentId
        }
        return try await activity.getOnchainActivityByTxId(txid: metadata.paymentId, walletId: metadata.walletId)?.id
    }

    private static func scopedTxId(_ activity: Activity) -> String? {
        guard case let .onchain(onchain) = activity else { return nil }
        return "\(onchain.walletId):\(onchain.txId):\(onchain.txType)"
    }

    private static func rawId(_ activity: Activity) -> String {
        switch activity {
        case let .lightning(lightning): lightning.id
        case let .onchain(onchain): onchain.id
        }
    }

    private static func scopedId(_ activity: Activity) -> String {
        switch activity {
        case let .lightning(lightning): "\(lightning.walletId):\(lightning.id)"
        case let .onchain(onchain): "\(onchain.walletId):\(onchain.id)"
        }
    }
}
