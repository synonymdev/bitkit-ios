@testable import Bitkit
import BitkitCore
import os
import XCTest

/// A backup whose activities come after the wallet's events were applied.
final class OnchainActivityRestoreTests: XCTestCase {
    private func activity(_ id: String, txid: String, _ change: (inout OnchainActivity) -> Void = { _ in }) -> OnchainActivity {
        var activity = OnchainActivity(
            walletId: "wallet0", id: id, txType: .received, txId: txid, value: 1000, fee: 0, feeRate: 1, address: "address", confirmed: false,
            timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: nil, channelId: nil,
            transferTxId: nil, contact: nil, createdAt: 1, updatedAt: 1, seenAt: nil
        )
        change(&activity)
        return activity
    }

    private struct Saved {
        var activities: [Activity] = []
        var tags: [ActivityTags] = []
    }

    private func restore(
        _ activities: [Activity], tags: [ActivityTags] = [], stored: [OnchainActivity] = [], storedTags: [String: [String]] = [:],
        detached: Set<String> = []
    ) async throws -> Saved {
        let saved = OSAllocatedUnfairLock(initialState: Saved())
        let isHeld = OSAllocatedUnfairLock(initialState: false)
        let restore = OnchainActivityRestore(
            whileNoEventIsApplied: { work in
                isHeld.withLock { $0 = true }
                try await work()
                isHeld.withLock { $0 = false }
            },
            stored: { txid, walletId in stored.first { $0.txId == txid && $0.walletId == walletId } },
            isContactDetached: { id, _ in detached.contains(id) },
            storedTags: { id, _ in storedTags[id] ?? [] },
            save: { activities, tags in
                XCTAssertTrue(isHeld.withLock { $0 }, "An event may be applied between the read and the write")
                saved.withLock { $0 = Saved(activities: activities, tags: tags) }
            }
        )
        try await restore.restore(activities, tags: tags)
        return saved.withLock { $0 }
    }

    func testATransactionTheWalletKnowsKeepsOneEntryWithWhatTheBackupKnows() async throws {
        let stored = activity("stored", txid: "aa") {
            $0.confirmed = true
            $0.boostTxIds = ["x"]
        }
        let restored = activity("restored", txid: "aa") {
            $0.contact = "contact"
            $0.seenAt = 7
            $0.isTransfer = true
            $0.channelId = "channel"
            $0.isBoosted = true
            $0.boostTxIds = ["x", "y"]
            $0.value = 999
        }
        let saved = try await restore(
            [.onchain(restored)], tags: [ActivityTags(walletId: "wallet0", activityId: "restored", tags: ["a", "b"])], stored: [stored],
            storedTags: ["stored": ["b", "c"]]
        )
        guard case let .onchain(merged)? = saved.activities.first, saved.activities.count == 1 else { return XCTFail("\(saved.activities)") }
        XCTAssertEqual(merged.id, "stored")
        XCTAssertTrue(merged.confirmed, "The wallet knows better than the backup")
        XCTAssertEqual(merged.value, 1000)
        XCTAssertEqual(merged.contact, "contact")
        XCTAssertEqual(merged.seenAt, 7)
        XCTAssertTrue(merged.isTransfer)
        XCTAssertEqual(merged.channelId, "channel")
        XCTAssertTrue(merged.isBoosted)
        XCTAssertEqual(merged.boostTxIds, ["x", "y"])
        XCTAssertEqual(saved.tags, [ActivityTags(walletId: "wallet0", activityId: "stored", tags: ["b", "c", "a"])])
    }

    /// With the pump itself: an event is being applied when the backup comes, and another one waits.
    func testARestoreDuringADrainWaitsForTheEventAndKeepsOneEntry() async throws {
        let store = FakeActivityStore(now: Date(timeIntervalSince1970: 1_800_000_000))
        let wallet = FakeOnchainWallet(name: "wallet", log: CallLog())
        let hold = Hold()
        var environment = store.environment
        let attributeContact = environment.attributeContact
        environment.attributeContact = {
            await hold.wait()
            await attributeContact($0, $1, $2, $3)
        }
        let pump = OnchainEventPump(environment: environment)
        await pump.setEffects(store.effects)
        wallet.addEvents([OnchainEventPumpTests.received(1)])
        let drain = Task { try await pump.drain(wallet, walletIndex: 0) }
        await hold.waitUntilReached()

        let saved = OSAllocatedUnfairLock(initialState: Saved())
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let backup = activity("restored", txid: OnchainEventPumpTests.txid(1)) {
            $0.walletId = "bitkit"
            $0.contact = "contact"
        }
        let restore = OnchainActivityRestore(
            whileNoEventIsApplied: { try await pump.whileNoEventIsApplied($0) },
            stored: { _, _ in
                reads.withLock { $0 += 1 }
                return store.activity(1)
            },
            isContactDetached: { _, _ in false }, storedTags: { _, _ in [] },
            save: { activities, tags in saved.withLock { $0 = Saved(activities: activities, tags: tags) } }
        )
        let restored = Task { try await restore.restore([.onchain(backup)], tags: []) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(reads.withLock { $0 }, 0, "The backup was read into an event that is being applied")

        hold.release()
        _ = try await drain.value
        try await restored.value
        guard case let .onchain(merged)? = saved.withLock({ $0.activities }).first else { return XCTFail("Nothing saved") }
        XCTAssertEqual(merged.id, store.activity(1)?.id)
        XCTAssertNotEqual(merged.id, "restored")
        XCTAssertEqual(merged.contact, "contact")
        XCTAssertNotNil(merged.seenAt, "The event was announced, so it is not told again")
    }

    func testAContactTheUserTookOffStaysOff() async throws {
        let restored = activity("restored", txid: "aa") { $0.contact = "contact" }
        let saved = try await restore([.onchain(restored)], stored: [activity("stored", txid: "aa")], detached: ["stored"])
        guard case let .onchain(merged)? = saved.activities.first else { return XCTFail("Nothing saved") }
        XCTAssertNil(merged.contact)
    }

    func testWhatTheWalletDoesNotKnowIsSavedAsItIs() async throws {
        let other = activity("other", txid: "bb")
        var hardware = activity("hardware", txid: "aa")
        hardware.walletId = "trezor"
        let tags = [ActivityTags(walletId: "wallet0", activityId: "other", tags: ["t"])]
        let saved = try await restore([.onchain(other), .onchain(hardware)], tags: tags, stored: [activity("stored", txid: "aa")])
        XCTAssertEqual(saved.activities, [.onchain(other), .onchain(hardware)])
        XCTAssertEqual(saved.tags, tags)
    }
}
