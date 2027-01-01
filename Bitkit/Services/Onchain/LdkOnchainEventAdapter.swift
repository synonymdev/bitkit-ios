import Foundation
import LDKNode

/// Turns ldk-node's on-chain events into the calls of `OnchainEventEffects`, so that what the app does on a change
/// of the wallet's transactions is written once, for the events of either wallet.
///
/// ldk-node hands each event to the app in two places, first to what tells the user and then to what refreshes the
/// wallet, so the adapter has one entry for each and keeps that order. Both are called on the main actor, inside the
/// handling of the event, and call the effects before they return, except where a check has to read the activities
/// first.
@MainActor
struct LdkOnchainEventAdapter {
    /// What an event of ldk-node has to pass before the user is told. The bitkit-core wallet's events need none of
    /// these: its pump decides from the activity's `seenAt`, which ldk-node's events do not set.
    struct Checks {
        /// Whether a receive is kept back while the first sync after a restore runs. `blockHeight` and
        /// `confirmationTime` are those of a confirmed event.
        var holdsReceive: @MainActor (_ txid: String, _ amountSats: Int64, _ blockHeight: UInt32?, _ confirmationTime: UInt64?) -> Bool
        /// Whether a payment that is first told as confirmed is a new one and not history.
        var isNewConfirmedReceive: @MainActor (_ confirmationTime: UInt64, _ blockHeight: UInt32) -> Bool
        /// Whether the replaced transaction was an incoming one.
        var isReceived: @Sendable (_ txid: String) async -> Bool
        /// Whether the app already knows that the transaction was replaced.
        var wasReplaced: @Sendable (_ txid: String) async -> Bool
    }

    let effects: OnchainEventEffects

    /// Tells the user about `event` through `effects.notice`. Does nothing for an event that is not an on-chain one.
    func announce(_ event: Event, checks: Checks) {
        switch event {
        case let .onchainTransactionReceived(txid, details):
            // A transaction seen in the mempool, once any restore hold lifts
            if !checks.holdsReceive(txid, details.amountSats, nil, nil) {
                noticeReceived(txid: txid, amountSats: details.amountSats)
            }
        case let .onchainTransactionConfirmed(txid, _, blockHeight, confirmationTime, details):
            Logger.info("Transaction confirmed: \(txid) at block \(blockHeight)")
            // A transaction can go straight to confirmed without an earlier received event
            if checks.holdsReceive(txid, details.amountSats, blockHeight, confirmationTime) {
                break
            }
            if checks.isNewConfirmedReceive(confirmationTime, blockHeight) {
                noticeReceived(txid: txid, amountSats: details.amountSats)
            } else {
                Logger.debug("Skipping received sheet for confirmed-only tx \(txid) confirmed at \(confirmationTime), height \(blockHeight)")
            }
        case let .onchainTransactionReplaced(txid, conflicts):
            Logger.info("Transaction replaced: \(txid) by \(conflicts.count) conflict(s)")
            Task { [effects] in
                let notice: OnchainEventNotice = await checks.isReceived(txid) ? .receivedReplaced(txid: txid) : .sentReplaced(txid: txid)
                await MainActor.run { effects.notice(notice) }
            }
        case let .onchainTransactionReorged(txid):
            Logger.warn("Transaction reorged: \(txid)")
            effects.notice(.unconfirmed(txid: txid))
        case let .onchainTransactionEvicted(txid):
            Task { [effects] in
                let wasReplaced = await checks.wasReplaced(txid)
                await MainActor.run {
                    if wasReplaced {
                        Logger.info("Transaction \(txid) was replaced, skipping evicted toast", context: "AppViewModel")
                        return
                    }
                    Logger.warn("Transaction removed from mempool: \(txid)")
                    effects.notice(.removed(txid: txid))
                }
            }
        default:
            break
        }
    }

    /// Tells `effects` that the list of transactions changed: `listed` for a transaction that arrived or confirmed,
    /// `unlisted` for one that was replaced, lost its block or left the mempool. Does nothing for another event.
    func list(_ event: Event) {
        switch event {
        case let .onchainTransactionReceived(txid, details):
            effects.listed(txid, false, false, details.outputs.compactMap(\.scriptpubkeyAddress))
        case let .onchainTransactionConfirmed(txid, _, _, _, details):
            effects.listed(txid, true, false, details.outputs.compactMap(\.scriptpubkeyAddress))
        case let .onchainTransactionReplaced(txid, _), let .onchainTransactionReorged(txid), let .onchainTransactionEvicted(txid):
            effects.unlisted(txid)
        default:
            break
        }
    }

    /// An event without an incoming amount tells the user nothing.
    private func noticeReceived(txid: String, amountSats: Int64) {
        guard amountSats > 0 else { return }
        effects.notice(.received(txid: txid, sats: UInt64(amountSats)))
    }
}

/// Runs `work` on the main actor: before it returns when the caller is there already, as the handling of an ldk-node
/// event is, and otherwise in a task of its own, so that a caller inside the wallet's turn never waits for it.
func onMainActorNowOrSoon(_ work: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(work)
    } else {
        Task { @MainActor in work() }
    }
}
