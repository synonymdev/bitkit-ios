@testable import Bitkit
import os
import Paykit
import XCTest

final class PaykitUnreadableStoreTests: XCTestCase {
    private struct Locked: Error {}

    private final class MemoryStateStore: PaykitEnrollmentStateStore {
        var state: PaykitEnrollmentState?
        var isLocked = false

        init(_ state: PaykitEnrollmentState?) {
            self.state = state
        }

        func load() throws -> PaykitEnrollmentState? {
            guard !isLocked else { throw Locked() }
            return state
        }

        func save(_ state: PaykitEnrollmentState) throws {
            guard !isLocked else { throw Locked() }
            self.state = state
        }

        /// As after a restore or an enrollment.
        func hasWallet(of appId: Data) {
            state?.appId = appId
            state?.replaced = nil
        }
    }

    private static let pubky = "pubky" + String(repeating: "y", count: 52)
    private static let scopes = PaykitSdkEnrollmentSteps.scopes.recordKey

    private let marker = PaykitEnrollmentState(
        reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: pubky, scopes: scopes,
        ringSession: "session"
    )

    /// Opens the wallet, whose store answers with `failures` in turn and opens after them, and tells how often it was asked. Each time
    /// in another start of the app, unless `hasReplaced` tells what this one did.
    private func open(
        _ states: MemoryStateStore, failing failures: [Error], hasReplaced: OSAllocatedUnfairLock<Bool> = .init(initialState: false)
    ) async -> (wallet: String?, error: Error?, tries: Int) {
        var tries = 0
        do {
            let wallet = try await PaykitUnreadableStore.replacing(marker: states, hasReplaced: hasReplaced) { () -> String? in
                tries += 1
                let failure = tries <= failures.count ? failures[tries - 1] : nil
                return try await PaykitUnreadableStore.opening {
                    if let failure {
                        throw failure
                    }
                    return "wallet"
                }
            }
            return (wallet, nil, tries)
        } catch {
            return (nil, error, tries)
        }
    }

    // MARK: When

    func testAStoreThatCantBeReadTwiceInARowIsReplaced() async throws {
        for failure in [WalletError.Storage(failure: .Corrupt), StorageError.Corrupt] as [Error] {
            let states = MemoryStateStore(marker)

            let opened = await open(states, failing: [failure, failure])

            XCTAssertEqual(opened.wallet, "wallet", "By itself, in the same opening")
            XCTAssertEqual(opened.tries, 3)
            let next = try XCTUnwrap(states.state)
            XCTAssertEqual(next.replaced, .init(reference: Data([1]), appId: Data([4])))
            XCTAssertNil(next.appId)
            XCTAssertNil(next.ringSession)
            XCTAssertNotEqual(next.reference, marker.reference)
            XCTAssertTrue(next.matches(identity: Self.pubky, scopes: Self.scopes))
        }
    }

    /// Pubky Ring names the pubky without the prefix.
    func testAnAppOfAPubkyRingManagesComesInThePlaceOfOneWhoseStoreCantBeRead() async throws {
        var approved = marker
        approved.identity = String(Self.pubky.dropFirst(5))
        let states = MemoryStateStore(approved)

        _ = await open(states, failing: [WalletError.Storage(failure: .Corrupt), WalletError.Storage(failure: .Corrupt)])

        let next = try XCTUnwrap(states.state)
        XCTAssertEqual(
            PaykitWalletService.storeReset(state: next, identity: Self.pubky, storeExists: true, databaseExists: true, isSetAside: false), .init(),
            "The store that was set aside and the marker stay"
        )
        XCTAssertTrue(PaykitWalletService.restoresBackup(state: next, identity: Self.pubky, databaseExists: true, isSetAside: false))
        XCTAssertTrue(next.isManagedByRing)
    }

    func testAStoreThatOpensTheSecondTimeStays() async {
        let states = MemoryStateStore(marker)

        let opened = await open(states, failing: [WalletError.Storage(failure: .Corrupt)])

        XCTAssertEqual(opened.wallet, "wallet")
        XCTAssertEqual(opened.tries, 2)
        XCTAssertEqual(states.state, marker)
    }

    func testEveryErrorThatCanPassLeavesTheStoreAsItIs() async {
        let errors: [Error] = [
            WalletError.Storage(failure: .InUse), WalletError.Storage(failure: .NotOwner), WalletError.Storage(failure: .Unavailable),
            WalletError.Storage(failure: .Unknown), WalletError.Storage(failure: .Full), WalletError.Storage(failure: .Other),
            WalletError.Storage(failure: .TooLarge(size: 2, cap: 1)), StorageError.Unavailable, StorageError.InUse, StorageError.Full,
            WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")), WalletError.NotSigner, WalletError.UpdateRequired,
            WalletError.NotJoined, WalletError.Closed, WalletError.SignerRestoreRequired,
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_no_connection")), URLError(.notConnectedToInternet),
            Locked(), CancellationError(),
        ]
        for error in errors {
            let states = MemoryStateStore(marker)

            let alone = await open(states, failing: [error])
            let second = await open(states, failing: [WalletError.Storage(failure: .Corrupt), error])

            XCTAssertEqual(states.state, marker, "\(error)")
            for (opened, tries) in [(alone, 1), (second, 2)] {
                XCTAssertNil(opened.wallet, "\(error)")
                XCTAssertEqual(opened.tries, tries, "\(error)")
                XCTAssertEqual(opened.error.map { "\($0)" }, "\(error)")
            }
            // However often it comes.
            for _ in 1 ... 5 {
                _ = await open(states, failing: [error])
            }
            XCTAssertEqual(states.state, marker, "\(error)")
        }
    }

    func testAStoreThatBreaksAgainInTheSameStartOfTheAppIsntReplacedOnceMore() async {
        let states = MemoryStateStore(marker)
        let hasReplaced = OSAllocatedUnfairLock(initialState: false)
        let failures = [WalletError](repeating: .Storage(failure: .Corrupt), count: 9)
        _ = await open(states, failing: Array(failures.prefix(2)), hasReplaced: hasReplaced)
        states.hasWallet(of: Data([5]))
        let enrolled = states.state

        for _ in 1 ... 3 {
            let opened = await open(states, failing: failures, hasReplaced: hasReplaced)

            XCTAssertEqual(opened.tries, 2)
            XCTAssertEqual(states.state, enrolled)
            guard case WalletError.Storage(failure: .Corrupt)? = opened.error else {
                return XCTFail("\(String(describing: opened.error))")
            }
        }
    }

    func testTheNextStartOfTheAppReplacesAStoreThatNeverOpenedAgainAndKeepsBoth() async throws {
        let (storage, ended) = try directories()
        let states = MemoryStateStore(marker)
        let stores = ["first", "second"].map { Data($0.utf8) }

        for store in stores {
            try store.write(to: PaykitWalletStore.databaseUrl(in: storage))
            let opened = await open(states, failing: [WalletError](repeating: .Storage(failure: .Corrupt), count: 2))
            XCTAssertEqual(opened.wallet, "wallet")
            try PaykitUnreadableStore.setAside(for: states.state, storage: storage, ended: ended)
            states.hasWallet(of: Data([5]))
        }

        let kept = try FileManager.default.contentsOfDirectory(at: ended, includingPropertiesForKeys: nil)
        XCTAssertEqual(try Set(kept.map { try Data(contentsOf: PaykitWalletStore.databaseUrl(in: $0)) }), Set(stores))
    }

    func testNothingChangesWithoutTheMarkerNorForAnAppPubkyRingRemoved() async {
        let failures = [WalletError](repeating: .Storage(failure: .Corrupt), count: 9)
        let locked = MemoryStateStore(marker)
        locked.isLocked = true
        let whileLocked = await open(locked, failing: failures)
        XCTAssertTrue(whileLocked.error is Locked)
        XCTAssertEqual(locked.state, marker)

        var removed = marker
        removed.removedAppId = removed.appId
        for state in [removed, nil] {
            let states = MemoryStateStore(state)
            let opened = await open(states, failing: failures)
            XCTAssertNil(opened.wallet)
            XCTAssertEqual(states.state, state)
        }
    }

    // MARK: What comes in its place

    private func copy(_ appId: UInt8 = 4) -> PaykitStoreBackup.Store {
        PaykitStoreBackup.Store(appId: Data([appId]), cursor: .init(generation: 1, sequence: 7), data: Data([9]))
    }

    private let replaced = PaykitEnrollmentState.ReplacedApp(reference: Data([1]), appId: Data([4]))

    func testTheBackupIsTakenWhenThisPhoneStoredItLast() throws {
        XCTAssertEqual(try PaykitUnreadableStore.backup(copy(), for: replaced, usesThisPhone: false) { $0 == self.copy() }, copy())
        XCTAssertNil(try PaykitUnreadableStore.backup(nil, for: replaced, usesThisPhone: false) { _ in true }, "A new app")
        XCTAssertNil(
            try PaykitUnreadableStore.backup(copy(5), for: replaced, usesThisPhone: false) { _ in false }, "Of an app this phone never was"
        )
    }

    func testABackupOfAnotherPhoneIsOnlyTakenWhenTheUserAsksForIt() throws {
        XCTAssertThrowsError(try PaykitUnreadableStore.backup(copy(), for: replaced, usesThisPhone: false) { _ in false }) {
            guard case PaykitRequestsError.walletPaused = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try PaykitUnreadableStore.backup(copy(), for: replaced, usesThisPhone: true) { _ in false }, copy())
    }

    private func directories() throws -> (storage: URL, ended: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-unreadable-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("paykit")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        return (storage, root.appendingPathComponent("ended"))
    }

    private var replacement: PaykitEnrollmentState {
        PaykitEnrollmentState(
            reference: Data([7]), clientKey: Data([2]), authSecret: Data([3]), identity: Self.pubky, scopes: Self.scopes, replaced: replaced
        )
    }

    func testTheOldStoreIsKeptAndWhatBitkitKeepsBesideItGoesOn() throws {
        let fileManager = FileManager.default
        let (storage, ended) = try directories()
        let database = PaykitWalletStore.databaseUrl(in: storage)
        let journal = PaykitMethodJournalFile(url: storage.appendingPathComponent(PaykitMethodJournalFile.live.url.lastPathComponent))
        let paid = PaykitMethodAttempt(
            attemptId: "paid", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1, state: .paid
        )
        try journal.save([paid])
        try Data("old".utf8).write(to: database)
        let saved = PaykitWalletStore.backedUpUrl(in: storage)
        try Data("saved".utf8).write(to: saved)

        try PaykitUnreadableStore.setAside(for: marker, storage: storage, ended: ended)
        XCTAssertFalse(fileManager.fileExists(atPath: ended.path), "Only for a replaced app")
        try PaykitUnreadableStore.setAside(for: replacement, storage: storage, ended: ended)

        let old = ended.appendingPathComponent(replaced.reference.hex)
        XCTAssertEqual(try Data(contentsOf: PaykitWalletStore.databaseUrl(in: old)), Data("old".utf8))
        XCTAssertFalse(fileManager.fileExists(atPath: database.path))
        XCTAssertFalse(fileManager.fileExists(atPath: saved.path), "The backup holds nothing of the new store yet")
        XCTAssertEqual(try journal.load(), [paid])

        // The app was closed before the wallet was there, and goes on in its next start.
        try Data("new".utf8).write(to: database)
        try PaykitUnreadableStore.setAside(for: replacement, storage: storage, ended: ended)
        XCTAssertEqual(try Data(contentsOf: database), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: PaykitWalletStore.databaseUrl(in: old)), Data("old".utf8))
    }

    func testAnAppClosedRightAfterTheMoveStillGetsWhatBitkitKeeps() throws {
        let (storage, ended) = try directories()
        let requests = PaykitSentRequestFile.live.url.lastPathComponent
        try Data("[]".utf8).write(to: storage.appendingPathComponent(requests))
        try FileManager.default.createDirectory(at: ended, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: storage, to: ended.appendingPathComponent(replaced.reference.hex))

        try PaykitUnreadableStore.setAside(for: replacement, storage: storage, ended: ended)

        XCTAssertEqual(try Data(contentsOf: storage.appendingPathComponent(requests)), Data("[]".utf8))
    }
}
