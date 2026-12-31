import BitkitCore
import Foundation

/// What the wallet knows of the transactions of the sent deposits that Spark does not list.
struct SparkDepositFundings {
    enum Funding {
        /// It can confirm, or it did.
        case live
        /// The network dropped it. It can be sent again, or come back.
        case dropped
        /// Its activity no longer exists: a fee bump replaced it.
        case gone
    }

    /// By txid in lower case; none for a transaction the wallet does not know, such as one that was never sent.
    var byTxid: [String: Funding] = [:]
    /// Those the wallet still lists as not confirmed, by txid in lower case.
    var pending: Set<String> = []
    /// False when the wallet could not be asked: then no deposit is taken away.
    var isComplete = true

    static func read(
        _ sent: [String: SparkSentDeposit],
        listed: [SparkDeposit],
        pendingBroadcasts: () async throws -> [OnchainBroadcastEntry] = { try await OnchainWallets.sending.pendingBroadcasts() },
        doesExist: (String, String) async -> Bool? = { txid, walletId in
            try? await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)?.doesExist
        }
    ) async -> SparkDepositFundings {
        let known = Set(listed.map { $0.txid.lowercased() })
        let unlisted = sent.filter { key, deposit in !deposit.versions(followed: key).contains { known.contains($0.lowercased()) } }
        var fundings = SparkDepositFundings()
        var entries: [String: OnchainBroadcastEntry] = [:]
        // Only the app's own wallet lists its broadcasts
        if unlisted.values.contains(where: { $0.walletId == nil }) {
            do {
                entries = try await Dictionary(pendingBroadcasts().map { ($0.txid.lowercased(), $0) }) { first, _ in first }
            } catch {
                fundings.isComplete = false
            }
        }
        for (key, deposit) in unlisted {
            for version in deposit.versions(followed: key) {
                let txid = version.lowercased()
                if deposit.walletId == nil, let entry = entries[txid] {
                    fundings.pending.insert(txid)
                    fundings.byTxid[txid] = entry.state == .dropped ? .dropped : .live
                } else if let exists = await doesExist(version, deposit.walletId ?? WalletScope.default) {
                    fundings.byTxid[txid] = exists ? .live : .gone
                }
            }
        }
        return fundings
    }

    /// Whether Spark claimed the deposit in `txid`, or is at it: it lists it as claimed, or lists it no more while the
    /// transaction can still confirm. `kept` are the deposits kept after the same refresh. One that was replaced or
    /// dropped, or that the wallet cannot tell anything about, is not claimed.
    func isClaimed(_ txid: String, listed: [SparkDeposit], kept: [String: SparkSentDeposit]) -> Bool {
        listed.contains { $0.isClaimed && $0.txid.caseInsensitiveCompare(txid) == .orderedSame }
            || kept[txid] != nil && byTxid[txid.lowercased()] == .live
    }
}

/// What a refresh of Spark changes in the sent deposits. Each is followed as the transaction that can confirm: the one
/// Spark lists, else the newest one the wallet knows. One the network dropped leaves the banner and the pending amount
/// and comes back once it is seen again. One whose funding is gone for good is no longer kept, unless another transaction
/// of it is on its way out, which the wallet knows only a moment later.
struct SparkSentDepositChanges {
    /// The deposits to keep now.
    private(set) var deposits: [String: SparkSentDeposit]
    /// Those followed as another transaction now, from the earlier to the new one.
    private(set) var moved: [String: String] = [:]
    /// Dropped before and seen again.
    private(set) var returned: [String] = []
    /// Dropped now, and not before.
    private(set) var dropped: [String] = []
    /// Every transaction of the deposits Spark claimed: one claimed is the payment claimed.
    private(set) var claimed: [String] = []
    private(set) var gone: [String] = []

    var isAny: Bool {
        !(moved.isEmpty && returned.isEmpty && dropped.isEmpty && claimed.isEmpty && gone.isEmpty)
    }

    /// Those whose claim is looked for again.
    var followed: [String] {
        Array(Set(returned).union(moved.values))
    }

    /// Those whose claim is not followed any more.
    var stopped: [String] {
        dropped + claimed + gone + moved.keys
    }

    /// - Parameter goingOut: The transactions handed on whose broadcast has no end yet, in lower case.
    init(
        _ sent: [String: SparkSentDeposit], listed: [SparkDeposit], fundings: SparkDepositFundings, dropped known: Set<String>,
        goingOut: Set<String> = [], now: Date
    ) {
        deposits = sent
        let claimedTxids = Set(listed.filter(\.isClaimed).map { $0.txid.lowercased() })
        let listedTxids = Set(listed.filter { !$0.isClaimed }.map { $0.txid.lowercased() })
        for (txid, deposit) in sent {
            let versions = deposit.versions(followed: txid)
            if versions.contains(where: { claimedTxids.contains($0.lowercased()) }) {
                claimed += versions
                deposits[txid] = nil
                continue
            }
            let listedVersion = versions.last { listedTxids.contains($0.lowercased()) }
            let states = listedVersion == nil ? versions.compactMap { fundings.byTxid[$0.lowercased()] } : []
            let isGoingOut = versions.contains { goingOut.contains($0.lowercased()) && fundings.byTxid[$0.lowercased()] == nil }
            // Spark never listed it in the time a deposit is kept, and the wallet no longer waits for it
            let isOver = listedVersion == nil && fundings.isComplete && deposit.isExpired(at: now)
                && !versions.contains { fundings.pending.contains($0.lowercased()) }
            if !isOver, let live = listedVersion ?? versions.last(where: { fundings.byTxid[$0.lowercased()] == .live }) {
                if live != txid {
                    deposits[txid] = nil
                    deposits[live] = deposit
                    moved[txid] = live
                }
                if known.contains(txid) {
                    returned.append(live)
                }
            } else if states.contains(.dropped) {
                if !known.contains(txid) {
                    dropped.append(txid)
                }
            } else if isOver || (fundings.isComplete && states.contains(.gone) && !isGoingOut) {
                gone.append(txid)
                deposits[txid] = nil
            }
        }
    }
}
