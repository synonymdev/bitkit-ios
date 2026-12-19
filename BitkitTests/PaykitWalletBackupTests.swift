@testable import Bitkit
import os
import Paykit
import XCTest

final class PaykitWalletBackupTests: XCTestCase {
    func testTheBackupReadsAndWritesTheOutcomeRanksByAndroidsNames() throws {
        let android = Data(#"{"appId":"0a0b","state":"AQI=","outcomes":{"a":"PAID","b":"NEEDS_CHECK","c":"FAILED","d":"OPEN"}}"#.utf8)

        let backup = try JSONDecoder().decode(PaykitWalletBackup.self, from: android)

        XCTAssertEqual(backup.outcomes, ["a": .paid, "b": .needsCheck, "c": .failed, "d": .open])
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(backup)) as? [String: Any])
        XCTAssertEqual(written["outcomes"] as? [String: String], ["a": "PAID", "b": "NEEDS_CHECK", "c": "FAILED", "d": "OPEN"])
        XCTAssertEqual(try JSONDecoder().decode(PaykitWalletBackup.self, from: Data(#"{"appId":"0a","state":""}"#.utf8)).outcomes, [:])
        XCTAssertNil(backup.identity, "Older backups name no identity")
    }

    func testTheBackupCarriesItsIdentity() throws {
        let backup = PaykitWalletBackup(appId: "0a", state: "AQ==", identity: "pk")

        let read = try JSONDecoder().decode(PaykitWalletBackup.self, from: JSONEncoder().encode(backup))

        XCTAssertEqual(read.identity, "pk")
    }

    func testAnUploadCarriesAParkedRestoreOrTheLastBackupWhileTheWalletIsClosed() async throws {
        let storage = MemoryWalletBackupStorage()
        let last = PaykitWalletBackup(appId: "01", state: "AQ==", outcomes: ["a": .paid])
        let fresh = PaykitWalletBackup(appId: "01", state: "Ag==")

        let none = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: { nil }, stored: { nil })
        XCTAssertNil(none)

        try PaykitWalletBackupRecord(backup: last, restorePending: true).save(to: storage.storage)
        let parked = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: {
            XCTFail("A restore that waits is never replaced by a fresh wallet's backup")
            return fresh
        }, stored: { nil })
        XCTAssertEqual(parked, last)

        try PaykitWalletBackupRecord(backup: last).save(to: storage.storage)
        let carried = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: { nil }, stored: {
            XCTFail("A backup kept here is carried without a read")
            return nil
        })
        XCTAssertEqual(carried, last)

        let opened = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: { fresh }, stored: { nil })
        XCTAssertEqual(opened, fresh)
        XCTAssertEqual(try PaykitWalletBackupRecord.load(from: storage.storage), PaykitWalletBackupRecord(backup: fresh))
    }

    func testAnUploadWithNoBackupKeptHereCarriesTheStoredOne() async throws {
        let storage = MemoryWalletBackupStorage()
        let remote = Data(#"{"paykitWallet":{"appId":"0a","state":"AQ==","identity":"pk"}}"#.utf8)

        let carried = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: { nil }, stored: { remote })

        let stored = PaykitWalletBackup(appId: "0a", state: "AQ==", identity: "pk")
        XCTAssertEqual(carried, stored)
        XCTAssertEqual(try PaykitWalletBackupRecord.load(from: storage.storage), PaykitWalletBackupRecord(backup: stored))
        do {
            _ = try await PaykitWalletBackupRecord.forUpload(storage: MemoryWalletBackupStorage().storage, open: { nil }, stored: { Data("x".utf8) })
            XCTFail("A stored backup that can't be read never counts as none")
        } catch is DecodingError {}
    }

    func testOnlyASignOutOrWipeForgetsARestoreThatWaits() throws {
        let storage = MemoryWalletBackupStorage()
        let backup = PaykitWalletBackup(appId: "0a", state: "AQ==")
        try PaykitWalletBackupRecord(backup: backup, restorePending: true).save(to: storage.storage)

        try PaykitWalletBackupRecord.forget(keepingPendingRestore: true, storage: storage.storage)
        XCTAssertEqual(try PaykitWalletBackupRecord.load(from: storage.storage)?.restorePending, true, "An abandoned sign-up keeps it")

        try PaykitWalletBackupRecord.forget(storage: storage.storage)
        XCTAssertNil(try PaykitWalletBackupRecord.load(from: storage.storage))

        try PaykitWalletBackupRecord(backup: backup).save(to: storage.storage)
        try PaykitWalletBackupRecord.forget(keepingPendingRestore: true, storage: storage.storage)
        XCTAssertNil(try PaykitWalletBackupRecord.load(from: storage.storage), "A backup the sign-up's wallet took goes with it")
    }

    func testASignOutDuringAnUploadKeepsItsForgetting() async throws {
        let storage = MemoryWalletBackupStorage()
        try PaykitWalletBackupRecord(backup: PaykitWalletBackup(appId: "0a", state: "AQ==")).save(to: storage.storage)
        let opens = OSAllocatedUnfairLock(initialState: 0)

        let upload = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: {
            // The sign-out forgets the backup while the closing wallet's is read; the wallet is gone at the next read.
            guard opens.withLock({ $0 += 1; return $0 }) == 1 else { return nil }
            try PaykitWalletBackupRecord.forget(storage: storage.storage)
            return PaykitWalletBackup(appId: "0a", state: "Ag==")
        }, stored: {
            XCTFail("The signed-out identity's stored backup is read again")
            return nil
        })

        XCTAssertNil(upload)
        XCTAssertNil(try PaykitWalletBackupRecord.load(from: storage.storage))
    }

    func testASignOutDuringAFirstUploadAfterAnEarlierOneKeepsItsForgetting() async throws {
        let storage = MemoryWalletBackupStorage()
        // An earlier sign-out left none kept; the new identity's first upload then races its own sign-out.
        try PaykitWalletBackupRecord.forget(storage: storage.storage)
        let opens = OSAllocatedUnfairLock(initialState: 0)

        let upload = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: {
            guard opens.withLock({ $0 += 1; return $0 }) == 1 else { return nil }
            try PaykitWalletBackupRecord.forget(storage: storage.storage)
            return PaykitWalletBackup(appId: "0b", state: "Ag==")
        }, stored: {
            XCTFail("The signed-out identity's stored backup is read again")
            return nil
        })

        XCTAssertNil(upload)
        XCTAssertNil(try PaykitWalletBackupRecord.load(from: storage.storage))
    }

    func testAnUploadsWriteLosesToAnyWriteSinceItsRead() throws {
        let storage = MemoryWalletBackupStorage()
        let read = storage.storage.writeCount
        try PaykitWalletBackupRecord.forget(storage: storage.storage)

        let written = try storage.storage.save(Data("upload".utf8), ifWriteCount: read)

        XCTAssertFalse(written)
        XCTAssertNil(try PaykitWalletBackupRecord.load(from: storage.storage), "The sign-out's forgetting stays")
        XCTAssertTrue(try storage.storage.save(Data("upload".utf8), ifWriteCount: storage.storage.writeCount))
    }

    func testAForgottenBackupIsNotReadBackWhileNoWalletIsOpen() async throws {
        let storage = MemoryWalletBackupStorage()
        try PaykitWalletBackupRecord(backup: PaykitWalletBackup(appId: "0a", state: "AQ==")).save(to: storage.storage)
        try PaykitWalletBackupRecord.forget(storage: storage.storage)

        let upload = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: { nil }, stored: {
            XCTFail("The signed-out identity's stored backup is read again")
            return nil
        })

        XCTAssertNil(upload)
    }

    func testAStoredBackupWithoutAWalletIsReadOnce() async throws {
        let storage = MemoryWalletBackupStorage()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let stored: () async throws -> Data? = {
            reads.withLock { $0 += 1 }
            return Data(#"{"version":1}"#.utf8)
        }

        let first = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: { nil }, stored: stored)
        let second = try await PaykitWalletBackupRecord.forUpload(storage: storage.storage, open: { nil }, stored: stored)

        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertNil(try PaykitWalletBackupRecord.load(from: storage.storage))
    }

    func testAWalletThatNeverRestoredKeepsItsRemotePaykitWalletBackupOnce() async throws {
        let legacy = MemoryLegacyFields()
        let wallets = MemoryWalletBackupStorage()
        let remote = Data(#"{"paykitWallet":{"appId":"0a","state":"AQ==","outcomes":{"a":"PAID"}}}"#.utf8)

        _ = try await LegacyPaykitWalletBackup.retained(storage: legacy.storage, walletStorage: wallets.storage) { remote }

        let record = try XCTUnwrap(PaykitWalletBackupRecord.load(from: wallets.storage))
        XCTAssertEqual(record, PaykitWalletBackupRecord(backup: PaykitWalletBackup(appId: "0a", state: "AQ==", outcomes: ["a": .paid])))
    }
}

@MainActor
final class PaykitWalletRestoreTests: XCTestCase {
    private func state(reconciling: Bool, registrations: [UInt64] = []) -> WalletRestoreState {
        WalletRestoreState(reconciling: reconciling, cursor: nil, registrations: registrations, alarm: nil)
    }

    func testRegistrationsAreAskedBeforeTheReconciliationWhichRunsOnce() async throws {
        let wallet = FakeRestoreWallet(state: state(reconciling: true, registrations: [7, 9]))
        let restore = PaykitWalletRestore()
        let handled = HandledOutcomes()

        try await restore.afterReceive(wallet, handle: handled.record)
        XCTAssertEqual(restore.question, .registrations([7, 9]))
        let earlyReconciles = await wallet.reconciles
        XCTAssertEqual(earlyReconciles, 0)

        await wallet.set(state: state(reconciling: true))
        try await restore.confirmRegistrations([7, 9], wallet: wallet, handle: handled.record)
        try await restore.afterReceive(wallet, handle: handled.record)

        let confirmed = await wallet.confirmed
        XCTAssertEqual(confirmed, [[7, 9]])
        let reconciles = await wallet.reconciles
        XCTAssertEqual(reconciles, 1)
        let outcomes = await handled.attempts
        XCTAssertEqual(outcomes, ["resolved"])
        XCTAssertEqual(restore.question, .reconciled(hasDoubtful: false, isPayerSkipped: true))

        try await restore.endReconciliation(wallet: wallet)
        let ended = await wallet.ended
        XCTAssertEqual(ended, 1)
        XCTAssertNil(restore.question)
    }

    func testQuestionsComeOneAtATimeInTheOrderTheRestoreNeeds() async throws {
        let held = HeldList(payee: Data([1]), appId: Data([2]), version: ListVersion(generation: 1, counter: 0), msgId: "m1")
        let wallet = FakeRestoreWallet(state: state(reconciling: false, registrations: [3]), held: [held])
        let restore = PaykitWalletRestore()
        try await restore.afterReceive(wallet, handle: { _ in })
        restore.raiseOwnRecordConflict([Data([1])])
        restore.askDevice()
        restore.refuseNamingKey()

        XCTAssertEqual(restore.question, .device, "The device question still open comes first")
        XCTAssertTrue(restore.answer(.knownWiped, attempt: PaykitOpenAttempt(), generation: restore.generation))
        XCTAssertEqual(restore.question, .registrations([3]), "An answer clears the naming key refusal it retries")
        restore.refuseNamingKey()
        XCTAssertEqual(restore.question, .namingKey)
        restore.dismissNamingKey()
        XCTAssertEqual(restore.question, .registrations([3]))

        await wallet.set(state: state(reconciling: false))
        try await restore.afterReceive(wallet, handle: { _ in })
        XCTAssertEqual(restore.question, .held(held))
        restore.dismissHeldList(held)
        XCTAssertEqual(restore.question, .ownRecordConflict)
        restore.dismissOwnRecordConflict()
        XCTAssertNil(restore.question)
    }

    func testTheDeviceQuestionPutOffWaitsForTheNextVisit() {
        let restore = PaykitWalletRestore()
        restore.askDevice()

        restore.dismissDevice()
        XCTAssertNil(restore.question, "Later puts it off")
        restore.clearDismissals()
        XCTAssertEqual(restore.question, .device, "The next visit asks again")

        XCTAssertTrue(restore.answer(.inPossession, attempt: PaykitOpenAttempt(), generation: restore.generation))
        restore.askDeviceAgain(generation: restore.generation)
        restore.putOff(.device)
        XCTAssertNil(restore.question, "An answer whose open failed isn't asked over its error at once")
    }

    func testSetUpAsNewWhoseOpenFailedAsksTheNamingKeyQuestionAgain() {
        let restore = PaykitWalletRestore()
        restore.refuseNamingKey()

        XCTAssertTrue(restore.answer(.unaccountedFor, attempt: PaykitOpenAttempt(), generation: restore.generation))
        restore.askDeviceAgain(generation: restore.generation)
        XCTAssertEqual(restore.question, .namingKey, "The question answered comes back, not the device one")
        restore.putOff(.namingKey)
        XCTAssertNil(restore.question, "Not over the error at once")
        restore.clearDismissals()
        XCTAssertEqual(restore.question, .namingKey, "The next visit asks again")
    }

    func testADeviceAnswerRestoresOnlyWithinItsAttemptAndOnce() {
        let restore = PaykitWalletRestore()
        let attempt = PaykitOpenAttempt()

        XCTAssertFalse(restore.answer(.inPossession, attempt: attempt, generation: restore.generation), "No question is open")
        XCTAssertNil(restore.takeDevice(attempt: attempt))

        restore.askDevice()
        XCTAssertTrue(restore.answer(.inPossession, attempt: attempt, generation: restore.generation))
        XCTAssertNil(restore.takeDevice(attempt: PaykitOpenAttempt()), "Another start never uses it")
        XCTAssertNil(restore.takeDevice(attempt: attempt), "A start that didn't use it drops it")

        restore.askDevice()
        XCTAssertTrue(restore.answer(.inPossession, attempt: attempt, generation: restore.generation))
        XCTAssertEqual(restore.takeDevice(attempt: attempt), .inPossession)
        XCTAssertNil(restore.takeDevice(attempt: attempt))

        restore.askDevice()
        XCTAssertTrue(restore.answer(.inPossession, attempt: attempt, generation: restore.generation))
        restore.dropAnswer(for: attempt)
        XCTAssertNil(restore.takeDevice(attempt: attempt), "A start that ended without it drops it")

        restore.askDevice()
        XCTAssertTrue(restore.answer(.knownWiped, attempt: attempt, generation: restore.generation))
        attempt.end()
        XCTAssertNil(restore.takeDevice(attempt: attempt), "A shutdown or wipe ended the start it was given for")

        restore.askDevice()
        let before = restore.generation
        restore.reset()
        restore.askDevice()
        XCTAssertFalse(restore.answer(.inPossession, attempt: PaykitOpenAttempt(), generation: before), "Given before a sign-out or wipe")
    }

    func testAnOwnRecordConflictIsRaisedOncePerEvent() {
        let restore = PaykitWalletRestore()
        restore.raiseOwnRecordConflict([Data([1])])
        restore.dismissOwnRecordConflict()

        restore.raiseOwnRecordConflict([Data([1])])
        XCTAssertNil(restore.question, "A conflict the feed can't acknowledge yet isn't asked again")
        restore.raiseOwnRecordConflict([Data([1]), Data([2])])
        XCTAssertEqual(restore.question, .ownRecordConflict)
    }

    func testTheFeedAndAnAnswerNeverBothReconcile() async throws {
        let wallet = FakeRestoreWallet(state: state(reconciling: true))
        let restore = PaykitWalletRestore()
        let (gate, open) = AsyncStream<Void>.makeStream()
        await wallet.set(reconcileGate: gate)

        let feed = Task { try await restore.afterReceive(wallet, handle: { _ in }) }
        while await wallet.reconciles == 0 {
            await Task.yield()
        }
        try await restore.refuseRegistrations([], wallet: wallet, handle: { _ in })
        open.finish()
        try await feed.value

        let reconciles = await wallet.reconciles
        XCTAssertEqual(reconciles, 1)
        let refused = await wallet.refused
        XCTAssertEqual(refused, [[]])
    }

    func testAFeedReadThatAnAnswerOvertookBringsNothingBack() async throws {
        let wallet = FakeRestoreWallet(state: state(reconciling: false, registrations: [7]))
        let restore = PaykitWalletRestore()
        try await restore.afterReceive(wallet, handle: { _ in })
        let (gate, open) = AsyncStream<Void>.makeStream()
        await wallet.set(stateGate: gate)

        let feed = Task { try await restore.afterReceive(wallet, handle: { _ in }) }
        while await wallet.stateReads < 2 {
            await Task.yield()
        }
        try await restore.confirmRegistrations([7], wallet: wallet, handle: { _ in })
        open.finish()
        try await feed.value

        XCTAssertNil(restore.question, "The registrations read before the answer aren't asked again")
    }

    func testAnAnswerTheWalletTookIsClearedEvenWhenTheNextReadFails() async throws {
        let wallet = FakeRestoreWallet(state: state(reconciling: false, registrations: [7]))
        let restore = PaykitWalletRestore()
        try await restore.afterReceive(wallet, handle: { _ in })
        await wallet.set(failsHeldReads: true)

        // The answer was taken: the read after it failing is no failure of the answer.
        try await restore.confirmRegistrations([7], wallet: wallet, handle: { _ in })

        XCTAssertNil(restore.question)
    }

    func testARegistrationsAnswerThatFailedWaitsForTheNextVisit() async throws {
        let wallet = FakeRestoreWallet(state: state(reconciling: false, registrations: [7]))
        let restore = PaykitWalletRestore()
        try await restore.afterReceive(wallet, handle: { _ in })

        restore.putOff(.registrations([7]))
        XCTAssertNil(restore.question, "Not shown again over the error")
        restore.clearDismissals()

        XCTAssertEqual(restore.question, .registrations([7]))
    }

    func testADeviceQuestionComesBackOnlyForItsGenerationAndNotOverTheNamingKeys() {
        let restore = PaykitWalletRestore()
        let started = restore.generation
        restore.askDevice()
        XCTAssertTrue(restore.answer(.knownWiped, attempt: PaykitOpenAttempt(), generation: started))

        restore.askDeviceAgain(generation: started)
        XCTAssertEqual(restore.question, .device, "The open failed: asked again")

        XCTAssertTrue(restore.answer(.knownWiped, attempt: PaykitOpenAttempt(), generation: started))
        restore.refuseNamingKey()
        restore.askDeviceAgain(generation: started)
        XCTAssertEqual(restore.question, .namingKey)

        restore.reset()
        restore.askDeviceAgain(generation: started)
        XCTAssertNil(restore.question, "A sign-out or wipe came since")
    }

    func testAStartAfterARefusedNamingKeyKeepsTheNamingKeyQuestion() {
        let restore = PaykitWalletRestore()
        restore.refuseNamingKey()

        restore.askDevice()

        XCTAssertEqual(restore.question, .namingKey, "A later start, such as Retry, doesn't turn it back into the device question")
    }

    func testARetryAfterLaterAsksTheNamingKeyAgain() {
        let restore = PaykitWalletRestore()
        restore.refuseNamingKey()
        restore.dismissNamingKey()
        XCTAssertNil(restore.question)

        // Retry starts the wallet, which finds the restore still waiting.
        restore.askDevice()

        XCTAssertEqual(restore.question, .namingKey)
    }

    func testALaterGivenWhileAStartRanKeepsTheNamingKeyPutOff() {
        let restore = PaykitWalletRestore()
        restore.refuseNamingKey()
        let dismissalsAtStart = restore.namingKeyDismissals

        // Later, while the start still runs.
        restore.dismissNamingKey()
        restore.askDevice(unlessDismissedSince: dismissalsAtStart)

        XCTAssertNil(restore.question, "That start doesn't bring the question straight back")
        restore.askDevice(unlessDismissedSince: restore.namingKeyDismissals)
        XCTAssertEqual(restore.question, .namingKey, "A start begun after the Later asks again")
    }

    func testOneAnswerRunsAtATime() {
        let restore = PaykitWalletRestore()

        XCTAssertTrue(restore.beginAnswering())
        XCTAssertFalse(restore.beginAnswering(), "A contacts list opened anew while an answer runs shows no question")
        restore.endAnswering()

        XCTAssertTrue(restore.beginAnswering())
    }

    func testAVisitAsksAgainWhatLaterPutOff() async throws {
        let held = HeldList(payee: Data([1]), appId: Data([2]), version: ListVersion(generation: 1, counter: 0), msgId: "m1")
        let restore = PaykitWalletRestore()
        try await restore.afterReceive(FakeRestoreWallet(state: state(reconciling: false), held: [held]), handle: { _ in })
        restore.dismissHeldList(held)
        XCTAssertNil(restore.question)

        restore.clearDismissals()

        XCTAssertEqual(restore.question, .held(held))
    }

    func testAnAnswerThatOutlastsASignOutWritesNothingBack() async throws {
        let held = HeldList(payee: Data([1]), appId: Data([2]), version: ListVersion(generation: 1, counter: 0), msgId: "m1")
        let wallet = FakeRestoreWallet(state: state(reconciling: false), held: [held])
        let restore = PaykitWalletRestore()
        try await restore.afterReceive(wallet, handle: { _ in })
        await wallet.set(onConfirmHeld: { await restore.reset() })

        try await restore.confirmHeldList(held, wallet: wallet)

        XCTAssertNil(restore.question, "The held list read before the sign-out isn't shown after it")
    }
}

private actor FakeRestoreWallet: PaykitRestoreWallet {
    private var state: WalletRestoreState
    private let held: [HeldList]
    private(set) var reconciles = 0
    private(set) var confirmed: [[UInt64]] = []
    private(set) var ended = 0
    private(set) var refused: [[UInt64]] = []
    private var onConfirmHeld: (@Sendable () async -> Void)?
    private var reconcileGate: AsyncStream<Void>?
    private var stateGate: AsyncStream<Void>?
    private(set) var stateReads = 0
    private var failsHeldReads = false

    init(state: WalletRestoreState, held: [HeldList] = []) {
        self.state = state
        self.held = held
    }

    func set(state: WalletRestoreState) {
        self.state = state
    }

    func set(stateGate: AsyncStream<Void>) {
        self.stateGate = stateGate
    }

    func set(failsHeldReads: Bool) {
        self.failsHeldReads = failsHeldReads
    }

    func set(reconcileGate: AsyncStream<Void>) {
        self.reconcileGate = reconcileGate
    }

    func set(onConfirmHeld: @escaping @Sendable () async -> Void) {
        self.onConfirmHeld = onConfirmHeld
    }

    /// Read before its gate opens, so a gated read returns what was true when it began.
    func restoreState() async -> WalletRestoreState {
        let read = state
        stateReads += 1
        if let stateGate {
            self.stateGate = nil
            for await _ in stateGate {}
        }
        return read
    }

    func reconcile() async -> WalletReconciliation {
        reconciles += 1
        if let reconcileGate {
            for await _ in reconcileGate {}
        }
        return WalletReconciliation(resolved: [.paidUnreported(attemptId: "resolved")], doubtful: [], payerSkipped: true)
    }

    func confirmRestoredRegistrations(registrations: [UInt64]) {
        confirmed.append(registrations)
        state = WalletRestoreState(reconciling: state.reconciling, cursor: nil, registrations: [], alarm: nil)
    }

    func refuseRestoredRegistrations(registrations: [UInt64]) {
        refused.append(registrations)
    }

    func endConfirmedReconciliation() {
        ended += 1
    }

    func heldLists() throws -> [HeldList] {
        if failsHeldReads {
            throw URLError(.notConnectedToInternet)
        }
        return held
    }

    func confirmHeldList(held _: HeldList) async {
        await onConfirmHeld?()
    }
}

private actor HandledOutcomes {
    private(set) var attempts: [String] = []

    nonisolated var record: @Sendable ([PaymentOutcome]) async throws -> Void {
        { outcomes in await self.add(outcomes.map(PaykitOutcomeRank.attemptId)) }
    }

    private func add(_ ids: [String]) {
        attempts += ids
    }
}

private final class MemoryWalletBackupStorage: @unchecked Sendable {
    var data: Data?

    /// One storage, as the keychain's, so every caller counts the same writes.
    private(set) lazy var storage = PaykitWalletBackupRecord.Storage(load: { self.data }, save: { self.data = $0 })
}

private final class MemoryLegacyFields: @unchecked Sendable {
    var data: Data?

    var storage: LegacyPaykitWalletBackup.Storage {
        LegacyPaykitWalletBackup.Storage(load: { self.data }, save: { self.data = $0 })
    }
}
