@testable import Bitkit
import BitkitCore
import CryptoKit
import os
import Paykit
import XCTest

final class PaykitWalletStoreTests: XCTestCase {
    private final class Failures: @unchecked Sendable {
        private let lock = NSLock()
        private var failures: [String] = []

        var all: [String] {
            lock.withLock { failures }
        }

        func add(_ failure: String) {
            lock.withLock { failures.append(failure) }
        }
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-store-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testCommitNeedsTheExactLiveOwner() throws {
        let store = try PaykitWalletStore(directory: directory)
        let owner = Data([1])
        XCTAssertFalse(try store.commitIf(namespace: "ns", owner: owner, writes: [.put(key: Data([1]), value: Data([9]))]))

        XCTAssertTrue(try store.acquire(namespace: "ns", owner: owner))
        XCTAssertFalse(try store.commitIf(namespace: "ns", owner: Data([2]), writes: [.put(key: Data([1]), value: Data([8]))]))
        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: [.put(key: Data([1]), value: Data([9]))]))
        XCTAssertEqual(try store.get(namespace: "ns", key: Data([1])), Data([9]))
        XCTAssertNil(try store.get(namespace: "other", key: Data([1])))
    }

    func testStaleReleaseLeavesTheNewerOwner() throws {
        let store = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([1])))
        try store.release(namespace: "ns", owner: Data([1]))
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: Data([2])))

        try store.release(namespace: "ns", owner: Data([1]))

        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: Data([2]), writes: [.put(key: Data([1]), value: Data([1]))]))
    }

    func testAnotherHandleOnTheSameStoreCannotAcquireUntilRelease() throws {
        let first = try PaykitWalletStore(directory: directory)
        let second = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try first.acquire(namespace: "ns", owner: Data([1])))

        XCTAssertFalse(try second.acquire(namespace: "ns", owner: Data([2])))
        XCTAssertTrue(try second.acquire(namespace: "other", owner: Data([2])))

        try first.release(namespace: "ns", owner: Data([1]))
        XCTAssertTrue(try second.acquire(namespace: "ns", owner: Data([2])))
    }

    func testScanIsAscendingByteOrderWithAfterLimitAndPrefixDelete() throws {
        let store = try PaykitWalletStore(directory: directory)
        let owner = Data([1])
        XCTAssertTrue(try store.acquire(namespace: "ns", owner: owner))
        let keys = [Data([0x01, 0xFF]), Data([0x01]), Data([0x01, 0x00]), Data([0x02]), Data([0x00, 0x01])]
        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: keys.map { .put(key: $0, value: $0) }))

        let all = try store.scan(namespace: "ns", prefix: Data([0x01]), after: nil, limit: 10).map(\.key)
        XCTAssertEqual(all, [Data([0x01]), Data([0x01, 0x00]), Data([0x01, 0xFF])])
        let page = try store.scan(namespace: "ns", prefix: Data(), after: Data([0x01]), limit: 2).map(\.key)
        XCTAssertEqual(page, [Data([0x01, 0x00]), Data([0x01, 0xFF])])

        XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: [.deletePrefix(prefix: Data([0x01]))]))
        let left = try store.scan(namespace: "ns", prefix: Data(), after: nil, limit: 10).map(\.key)
        XCTAssertEqual(left, [Data([0x00, 0x01]), Data([0x02])])
    }

    func testCommittedDataSurvivesReopening() throws {
        let owner = Data([1])
        do {
            let store = try PaykitWalletStore(directory: directory)
            XCTAssertTrue(try store.acquire(namespace: "ns", owner: owner))
            XCTAssertTrue(try store.commitIf(namespace: "ns", owner: owner, writes: [.put(key: Data([1]), value: Data())]))
        }

        let reopened = try PaykitWalletStore(directory: directory)
        XCTAssertEqual(try reopened.get(namespace: "ns", key: Data([1])), Data())
        XCTAssertTrue(try reopened.acquire(namespace: "ns", owner: Data([2])))
    }

    func testTwoHandlesCommitToTheirOwnNamespacesConcurrently() throws {
        let stores = try [PaykitWalletStore(directory: directory), PaykitWalletStore(directory: directory)]
        XCTAssertTrue(try stores[0].acquire(namespace: "a", owner: Data([1])))
        XCTAssertTrue(try stores[1].acquire(namespace: "b", owner: Data([2])))
        let namespaces = ["a", "b"]
        let owners = [Data([1]), Data([2])]
        let failures = Failures()

        DispatchQueue.concurrentPerform(iterations: 200) { index in
            let handle = index % 2
            let key = Data([UInt8(index / 2)])
            do {
                let committed = try stores[handle].commitIf(
                    namespace: namespaces[handle], owner: owners[handle], writes: [.put(key: key, value: key)]
                )
                if !committed {
                    failures.add("refused \(index)")
                }
            } catch {
                failures.add("\(index): \(error)")
            }
        }

        XCTAssertEqual(failures.all, [])
        XCTAssertEqual(try stores[0].scan(namespace: "a", prefix: Data(), after: nil, limit: 200).count, 100)
        XCTAssertEqual(try stores[1].scan(namespace: "b", prefix: Data(), after: nil, limit: 200).count, 100)
    }

    func testTheStoreIsExcludedFromBackup() throws {
        _ = try PaykitWalletStore(directory: directory)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testEnrollmentBeginsAgainWithTheSameAppIdForTheSameReference() async throws {
        let enrollment = try WalletEnrollment(store: PaykitWalletStore(directory: directory))
        let reference = Data(repeating: 7, count: 16)

        let first = try await enrollment.beginEnrollment(reference: reference)
        let again = try await enrollment.beginEnrollment(reference: reference)

        XCTAssertEqual(first.appId, again.appId)
        XCTAssertEqual(first.appRecordPath, again.appRecordPath)
        let request = try await enrollment.prepareEnrollment(
            reference: reference, clientId: "bitkit.to", clientKey: Data(repeating: 1, count: 32),
            capabilities: first.appRecordPath + ":rw", authSecret: Data(repeating: 2, count: 32), scopes: PaykitSdkEnrollmentSteps.scopes
        )
        XCTAssertEqual(request.appId, first.appId)
        XCTAssertFalse(request.signedRequest.isEmpty)
    }
}

final class PaykitEnrollmentFlowTests: XCTestCase {
    private enum Step: Equatable {
        case begin, prepare, approve, restoreSigner, accept, complete
    }

    private struct Killed: Error {}

    private final class FakeSteps: PaykitEnrollmentSteps {
        var calls: [Step] = []
        var references: Set<Data> = []
        var authValues: Set<[Data]> = []
        var killAt: Step?
        var signerRestoreRequired = false
        var closed: [String] = []
        var onComplete: () -> Void = {}

        private func run(_ step: Step) throws {
            calls.append(step)
            if killAt == step {
                killAt = nil
                throw Killed()
            }
        }

        func begin(reference: Data) async throws -> EnrollmentInfo {
            references.insert(reference)
            try run(.begin)
            return EnrollmentInfo(appId: Data([0xA1]), appRecordPath: "/pub/paykit/v0/apps/a1")
        }

        func prepare(reference: Data, clientId _: String, clientKey: Data, capabilities: String, authSecret: Data) async throws
            -> EnrollmentRequest
        {
            XCTAssertEqual(capabilities, "/pub/paykit/v0/apps/a1:rw")
            references.insert(reference)
            authValues.insert([clientKey, authSecret])
            try run(.prepare)
            return EnrollmentRequest(appId: Data([0xA1]), requestHash: Data([1]), signedRequest: Data([2]))
        }

        func approveOwn(
            identitySecret _: Data,
            dispatchOrigin _: String,
            signedRequest: Data,
            clientId _: String,
            clientKey: Data,
            capabilities _: String,
            authSecret: Data
        ) async throws -> SelfEnrollmentApproval {
            XCTAssertEqual(signedRequest, Data([2]))
            authValues.insert([clientKey, authSecret])
            try run(.approve)
            if signerRestoreRequired {
                throw WalletError.SignerRestoreRequired
            }
            return SelfEnrollmentApproval(identity: Data([3]), claim: Data([4]), caps: "")
        }

        func restoreOwnSigner(identitySecret _: Data) async throws {
            try run(.restoreSigner)
            signerRestoreRequired = false
        }

        func accept(reference: Data, identity _: Data, claim _: Data) async throws {
            references.insert(reference)
            try run(.accept)
        }

        func complete(reference: Data) async throws -> String {
            references.insert(reference)
            try run(.complete)
            onComplete()
            return "wallet"
        }

        func close(_ wallet: String) async {
            closed.append(wallet)
        }
    }

    private final class MemoryStateStore: PaykitEnrollmentStateStore {
        var state: PaykitEnrollmentState?
        var refusesInstalledState = false

        func load() throws -> PaykitEnrollmentState? {
            state
        }

        func save(_ state: PaykitEnrollmentState) throws {
            if refusesInstalledState, state.appId != nil {
                throw Killed()
            }
            self.state = state
        }
    }

    private func flow(_ steps: FakeSteps, _ stateStore: MemoryStateStore, identity: String = "pubkyA") -> PaykitEnrollmentFlow<FakeSteps> {
        var counter: UInt8 = 0
        return PaykitEnrollmentFlow(steps: steps, stateStore: stateStore, clientId: "bitkit.to", identity: identity, random: { count in
            counter += 1
            return Data(repeating: counter, count: count)
        })
    }

    private func enroll(_ flow: PaykitEnrollmentFlow<FakeSteps>, takeOver: Bool = false) async throws -> String {
        try await flow.enroll(identitySecret: Data([9]), dispatchOrigin: "https://dispatch.example", confirmSignerTakeover: { takeOver })
    }

    func testAKillAtAnyStepResumesWithTheSameReferenceAndAuthValues() async throws {
        for killAt in [Step.begin, .prepare, .approve, .accept, .complete] {
            let steps = FakeSteps()
            let stateStore = MemoryStateStore()
            steps.killAt = killAt
            do {
                _ = try await enroll(flow(steps, stateStore))
                XCTFail("expected the kill at \(killAt)")
            } catch is Killed {}
            XCTAssertNil(stateStore.state?.appId)

            let wallet = try await enroll(flow(steps, stateStore))

            XCTAssertEqual(wallet, "wallet")
            XCTAssertEqual(steps.references, [stateStore.state?.reference], "kill at \(killAt)")
            XCTAssertEqual(steps.authValues.count, 1, "kill at \(killAt)")
            XCTAssertEqual(stateStore.state?.appId, Data([0xA1]))
        }
    }

    func testAFailedSaveAfterCompletionShutsTheWalletDown() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        stateStore.refusesInstalledState = true

        do {
            _ = try await enroll(flow(steps, stateStore))
            XCTFail("expected the save to fail")
        } catch is Killed {}

        XCTAssertEqual(steps.closed, ["wallet"])
        XCTAssertNil(stateStore.state?.appId)
    }

    func testAnEndedAttemptShutsDownTheWalletItsEnrollmentCompleted() async throws {
        let steps = FakeSteps()
        let attempt = PaykitOpenAttempt()
        let stateStore = PaykitAttemptStateStore(base: MemoryStateStore(), attempt: attempt)
        let flow = PaykitEnrollmentFlow(steps: steps, stateStore: stateStore, clientId: "bitkit.to", identity: "pubkyA")
        steps.onComplete = { attempt.end() }

        do {
            _ = try await flow.enroll(identitySecret: Data([9]), dispatchOrigin: "https://dispatch.example", confirmSignerTakeover: { false })
            XCTFail("expected the ended attempt to refuse the save")
        } catch is CancellationError {}

        XCTAssertEqual(steps.closed, ["wallet"])
    }

    func testSignerRestoreRequiredRestoresAndApprovesAgainOnlyOnTheUsersYes() async throws {
        let steps = FakeSteps()
        steps.signerRestoreRequired = true
        let stateStore = MemoryStateStore()

        do {
            _ = try await enroll(flow(steps, stateStore))
            XCTFail("expected SignerRestoreRequired")
        } catch WalletError.SignerRestoreRequired {}
        XCTAssertFalse(steps.calls.contains(.restoreSigner))

        steps.calls = []
        _ = try await enroll(flow(steps, stateStore), takeOver: true)

        XCTAssertEqual(steps.calls, [.begin, .prepare, .approve, .restoreSigner, .approve, .accept, .complete])
        XCTAssertEqual(steps.references.count, 1)
    }

    func testNoMarkerStartsAFreshEnrollment() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await enroll(flow(steps, stateStore))
        let firstReference = try XCTUnwrap(stateStore.state?.reference)

        stateStore.state = nil
        var counter: UInt8 = 100
        let fresh = PaykitEnrollmentFlow(steps: steps, stateStore: stateStore, clientId: "bitkit.to", identity: "pubkyA", random: { count in
            counter += 1
            return Data(repeating: counter, count: count)
        })
        _ = try await enroll(fresh)

        XCTAssertNotEqual(stateStore.state?.reference, firstReference)
        XCTAssertEqual(steps.references.count, 2)
    }

    func testAMarkerForAnotherIdentityStartsAFreshEnrollmentForTheActiveOne() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        _ = try await enroll(flow(steps, stateStore, identity: "pubkyA"))
        let firstReference = try XCTUnwrap(stateStore.state?.reference)
        stateStore.state?.appId = nil

        var counter: UInt8 = 100
        let other = PaykitEnrollmentFlow(steps: steps, stateStore: stateStore, clientId: "bitkit.to", identity: "pubkyB", random: { count in
            counter += 1
            return Data(repeating: counter, count: count)
        })
        _ = try await enroll(other)

        XCTAssertNotEqual(stateStore.state?.reference, firstReference)
        XCTAssertEqual(stateStore.state?.identity, "pubkyB")
        XCTAssertEqual(steps.references.count, 2)
    }

    func testAMarkerSavedWithoutAnIdentityStillDecodesAndEnrollsAfresh() async throws {
        let legacy = Data(#"{"reference":"AQ==","clientKey":"Ag==","authSecret":"Aw=="}"#.utf8)
        let decoded = try JSONDecoder().decode(PaykitEnrollmentState.self, from: legacy)
        XCTAssertNil(decoded.identity)
        XCTAssertEqual(decoded.reference, Data([1]))

        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        stateStore.state = decoded
        _ = try await enroll(flow(steps, stateStore))

        XCTAssertNotEqual(stateStore.state?.reference, decoded.reference)
        XCTAssertEqual(stateStore.state?.identity, "pubkyA")
    }

    func testAPendingMarkerForOtherScopesStartsAFreshEnrollmentWithTheCurrentScopes() async throws {
        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        var payOnly = flow(steps, stateStore)
        payOnly.scopes = WalletScopes(pay: true).recordKey
        _ = try await enroll(payOnly)
        let firstReference = try XCTUnwrap(stateStore.state?.reference)
        XCTAssertEqual(stateStore.state?.scopes, "pay")
        stateStore.state?.appId = nil

        var counter: UInt8 = 100
        let current = PaykitEnrollmentFlow(steps: steps, stateStore: stateStore, clientId: "bitkit.to", identity: "pubkyA", random: { count in
            counter += 1
            return Data(repeating: counter, count: count)
        })
        _ = try await enroll(current)

        XCTAssertNotEqual(stateStore.state?.reference, firstReference)
        XCTAssertEqual(stateStore.state?.scopes, PaykitSdkEnrollmentSteps.scopes.recordKey)
        XCTAssertEqual(
            PaykitSdkEnrollmentSteps.scopes.recordKey,
            "pay,request,allowance,allowanceExecute,contacts,manageContacts,recovery"
        )
    }

    func testAMarkerSavedWithoutScopesStillDecodesAndEnrollsAfresh() async throws {
        let legacy = Data(#"{"reference":"AQ==","clientKey":"Ag==","authSecret":"Aw==","identity":"pubkyA"}"#.utf8)
        let decoded = try JSONDecoder().decode(PaykitEnrollmentState.self, from: legacy)
        XCTAssertNil(decoded.scopes)

        let steps = FakeSteps()
        let stateStore = MemoryStateStore()
        stateStore.state = decoded
        _ = try await enroll(flow(steps, stateStore))

        XCTAssertNotEqual(stateStore.state?.reference, decoded.reference)
        XCTAssertEqual(stateStore.state?.scopes, PaykitSdkEnrollmentSteps.scopes.recordKey)
    }

    // MARK: - Signer takeover

    private func enroll(
        _ flow: PaykitEnrollmentFlow<FakeSteps>,
        takeover: PaykitSignerTakeover,
        attempt: PaykitOpenAttempt = PaykitOpenAttempt()
    ) async throws -> String? {
        try await PaykitWalletService.enroll(
            flow, identitySecret: Data([9]), dispatchOrigin: "https://dispatch.example", attempt: attempt, takeover: takeover
        )
    }

    @MainActor
    func testANoGivenBeforeTheEnrollmentStartedAnswersItsQuestion() async throws {
        let steps = FakeSteps()
        steps.signerRestoreRequired = true
        let takeover = PaykitSignerTakeover()
        let declinesAtStart = takeover.declines
        takeover.decline()

        let wallet = try await PaykitWalletService.enroll(
            flow(steps, MemoryStateStore()), identitySecret: Data([9]), dispatchOrigin: "https://dispatch.example",
            attempt: PaykitOpenAttempt(), takeover: takeover, declinesAtStart: declinesAtStart
        )

        XCTAssertNil(wallet)
        XCTAssertFalse(takeover.isPending, "A no given while the open signed in answers it too")
    }

    @MainActor
    func testWithoutAYesTheTakeoverWaitsAndRestoresNoSigner() async throws {
        let steps = FakeSteps()
        steps.signerRestoreRequired = true
        let takeover = PaykitSignerTakeover()

        let wallet = try await enroll(flow(steps, MemoryStateStore()), takeover: takeover)

        XCTAssertNil(wallet)
        XCTAssertTrue(takeover.isPending)
        XCTAssertFalse(steps.calls.contains(.restoreSigner))
    }

    @MainActor
    func testAYesRestoresTheSignerExactlyOnce() async throws {
        let steps = FakeSteps()
        steps.signerRestoreRequired = true
        let stateStore = MemoryStateStore()
        let takeover = PaykitSignerTakeover()
        let attempt = PaykitOpenAttempt()
        _ = try await enroll(flow(steps, stateStore), takeover: takeover, attempt: attempt)

        takeover.approve(attempt: attempt)
        XCTAssertFalse(takeover.isPending)
        let wallet = try await enroll(flow(steps, stateStore), takeover: takeover, attempt: attempt)

        XCTAssertEqual(wallet, "wallet")
        XCTAssertEqual(steps.calls.filter { $0 == .restoreSigner }.count, 1)

        steps.signerRestoreRequired = true
        let again = try await enroll(flow(steps, stateStore), takeover: takeover, attempt: attempt)

        XCTAssertNil(again)
        XCTAssertTrue(takeover.isPending)
        XCTAssertEqual(steps.calls.filter { $0 == .restoreSigner }.count, 1)
    }

    @MainActor
    func testDeclineClearsTheTakeover() async throws {
        let steps = FakeSteps()
        steps.signerRestoreRequired = true
        let takeover = PaykitSignerTakeover()
        let attempt = PaykitOpenAttempt()
        _ = try await enroll(flow(steps, MemoryStateStore()), takeover: takeover, attempt: attempt)
        XCTAssertTrue(takeover.isPending)

        takeover.approve(attempt: attempt)
        takeover.decline()

        XCTAssertFalse(takeover.isPending)
        XCTAssertFalse(takeover.takeApproval(identity: "pubkyA", attempt: attempt))
    }

    @MainActor
    func testAYesForOneIdentityIsNotUsedByAnother() async throws {
        let steps = FakeSteps()
        steps.signerRestoreRequired = true
        let takeover = PaykitSignerTakeover()
        let attempt = PaykitOpenAttempt()
        _ = try await enroll(flow(steps, MemoryStateStore(), identity: "pubkyA"), takeover: takeover, attempt: attempt)
        takeover.approve(attempt: attempt)

        let other = try await enroll(flow(steps, MemoryStateStore(), identity: "pubkyB"), takeover: takeover, attempt: attempt)

        XCTAssertNil(other)
        XCTAssertFalse(steps.calls.contains(.restoreSigner))
        XCTAssertFalse(takeover.takeApproval(identity: "pubkyA", attempt: attempt))
    }

    @MainActor
    func testAYesIsNotUsedByAnotherAttempt() async throws {
        let steps = FakeSteps()
        steps.signerRestoreRequired = true
        let takeover = PaykitSignerTakeover()
        let attempt = PaykitOpenAttempt()
        _ = try await enroll(flow(steps, MemoryStateStore()), takeover: takeover, attempt: attempt)
        takeover.approve(attempt: attempt)
        attempt.end()

        let later = try await enroll(flow(steps, MemoryStateStore()), takeover: takeover)

        XCTAssertNil(later)
        XCTAssertFalse(steps.calls.contains(.restoreSigner))
    }

    @MainActor
    func testAnEndedAttemptRaisesNoTakeover() async throws {
        let steps = FakeSteps()
        steps.signerRestoreRequired = true
        let takeover = PaykitSignerTakeover()
        let attempt = PaykitOpenAttempt()
        attempt.end()

        do {
            _ = try await enroll(flow(steps, MemoryStateStore()), takeover: takeover, attempt: attempt)
            XCTFail("expected the ended attempt to stop enrollment")
        } catch is CancellationError {}

        XCTAssertFalse(takeover.isPending)
    }
}

final class PaykitWalletLifecycleTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        private var _attempt: PaykitOpenAttempt?
        private var _released = false
        private var _opened = 0

        var events: [String] {
            lock.withLock { _events }
        }

        var attempt: PaykitOpenAttempt? {
            lock.withLock { _attempt }
        }

        var released: Bool {
            lock.withLock { _released }
        }

        func record(_ event: String) {
            lock.withLock { _events.append(event) }
        }

        func opening(_ attempt: PaykitOpenAttempt) -> String {
            lock.withLock {
                _attempt = attempt
                _opened += 1
                return "wallet\(_opened)"
            }
        }

        func release() {
            lock.withLock { _released = true }
        }
    }

    private func makeLifecycle(_ recorder: Recorder, holdOpen: Bool = false, failRemoval: Bool = false) -> PaykitWalletLifecycle<String> {
        PaykitWalletLifecycle(operations: .init(
            open: { attempt in
                let name = recorder.opening(attempt)
                while holdOpen, !recorder.released {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                if (try? attempt.write { recorder.record("marker \(name)") }) == nil {
                    recorder.record("marker refused")
                }
                return name
            },
            close: { recorder.record("close \($0)") },
            feed: { wallet, _ in
                recorder.record("feed \(wallet)")
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                recorder.record("feed ended \(wallet)")
            },
            removeStore: {
                recorder.record("remove store")
                if failRemoval {
                    throw CocoaError(.fileWriteNoPermission)
                }
            },
            opened: { recorder.record("opened") }
        ))
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0 ..< 2000 {
            if await condition() {
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func testAWipeDuringOpenShutsDownWhatTheStartOpenedAndWritesNothing() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdOpen: true)
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }

        let wipe = Task { try await lifecycle.wipe() }
        await waitUntil { recorder.attempt?.isCurrent == false }
        recorder.release()
        await start.value
        try await wipe.value

        XCTAssertEqual(recorder.events, ["marker refused", "close wallet1", "remove store"])
        XCTAssertFalse(recorder.events.contains("opened"))
        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)
    }

    func testAStartAndAWipeWaitForAWakeAndTheWipeEndsIt() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        let wake = Task {
            await lifecycle.whileClosed { attempt -> Bool? in
                recorder.record("wake")
                while attempt.isCurrent, !recorder.released {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                recorder.record(attempt.isCurrent ? "wake done" : "wake stopped")
                return true
            }
        }
        await waitUntil { recorder.events.contains("wake") }

        let start = Task { await lifecycle.start() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(recorder.events, ["wake"], "The start waits for the wake, so it never finds the store in use")
        recorder.release()
        _ = await wake.value
        await start.value
        let wakeWhileOpen = await lifecycle.whileClosed { _ -> Bool? in true }
        XCTAssertNil(wakeWhileOpen, "No wake opens a second handle while the app holds the wallet")
        await lifecycle.shutdown()

        let recorder2 = Recorder()
        let wiped = makeLifecycle(recorder2)
        let wake2 = Task {
            await wiped.whileClosed { attempt -> Bool? in
                recorder2.record("wake")
                while attempt.isCurrent {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                recorder2.record("wake stopped")
                return nil
            }
        }
        await waitUntil { recorder2.events.contains("wake") }
        try await wiped.wipe()
        _ = await wake2.value

        XCTAssertEqual(recorder2.events, ["wake", "wake stopped", "remove store"], "The wipe ends the wake and deletes the store after it")
    }

    func testACloseReturnsWhileTheFeedWaits() async {
        let waker = PaykitFeedWaker<Int>()
        let waiting = expectation(description: "the feed waits")
        let recorder = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" },
            close: { _ in },
            feed: { _, _ in
                while !Task.isCancelled {
                    // A wallet call that ignores cancellation and never answers.
                    _ = try? await waker.wait {
                        waiting.fulfill()
                        try? await Task.sleep(for: .seconds(3600))
                        return 0
                    }
                }
            },
            removeStore: {},
            endFeedWait: { waker.reset() },
            feedEnded: { recorder.record("feed ended") }
        ))
        await lifecycle.start()
        await fulfillment(of: [waiting], timeout: 5)

        await lifecycle.shutdown()

        XCTAssertEqual(recorder.events, ["feed ended"], "The close ended the wait and saw the feed end")
    }

    func testAShutdownWithNoFeedStillEndsTheFeedsWaitAndReads() async {
        let recorder = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in nil },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {},
            endFeedWait: { recorder.record("end wait") },
            feedEnded: { recorder.record("feed ended") }
        ))

        await lifecycle.shutdown()

        XCTAssertEqual(recorder.events, ["end wait", "feed ended"], "A wake or reads from before the shutdown go with it")
    }

    func testAWipeWaitsForAPaymentOutcomeStillBeingHandledBeforeItRemovesTheStore() async throws {
        let recorder = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" },
            close: { _ in recorder.record("close") },
            feed: { _, _ in },
            removeStore: { recorder.record("remove store") },
            drain: {
                try? await Task.sleep(for: .milliseconds(50))
                recorder.record("outcome handled")
            }
        ))
        await lifecycle.start()

        try await lifecycle.wipe()

        XCTAssertEqual(recorder.events, ["close", "outcome handled", "remove store"])
    }

    func testARunWithNoWalletOpenGetsTheAttemptAShutdownCalledLaterEnds() async {
        let lifecycle = makeLifecycle(Recorder())
        let given = OSAllocatedUnfairLock<PaykitOpenAttempt?>(initialState: nil)

        await lifecycle.runStep { _, attempt in given.withLock { $0 = attempt } }
        let attempt = given.withLock { $0 }
        XCTAssertEqual(attempt?.isCurrent, true)
        await lifecycle.shutdown()

        XCTAssertEqual(attempt?.isCurrent, false)
    }

    func testAShutdownWaitsForARunAndARunAfterItGetsNoWallet() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        let run = Task {
            await lifecycle.runStep { wallet, attempt in
                recorder.record("run \(wallet ?? "none") closing \(attempt == nil)")
                while !recorder.released {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                recorder.record("run ended")
            }
        }
        await waitUntil { recorder.events.contains("run wallet1 closing false") }

        let shutdown = Task { await lifecycle.shutdown() }
        try? await Task.sleep(nanoseconds: 20_000_000)
        let late = Task { await lifecycle.runStep { wallet, attempt in recorder.record("late \(wallet ?? "none") closing \(attempt == nil)") } }
        XCTAssertFalse(recorder.events.contains("close wallet1"), "The shutdown waits for the run")
        recorder.release()
        await run.value
        await shutdown.value
        await late.value

        let events = recorder.events.filter { !$0.hasPrefix("feed") && $0 != "opened" && !$0.hasPrefix("marker") }
        XCTAssertEqual(events, ["run wallet1 closing false", "run ended", "close wallet1", "late none closing false"])
    }

    func testATeardownDuringOpenNeverSeesTheLateWalletAndStartsNoFeed() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder, holdOpen: true)
        let start = Task { await lifecycle.start() }
        await waitUntil { recorder.attempt != nil }

        let shutdown = Task { await lifecycle.shutdown { recorder.record("teardown \($0)") } }
        await waitUntil { recorder.attempt?.isCurrent == false }
        recorder.release()
        await start.value
        await shutdown.value

        XCTAssertEqual(recorder.events, ["marker refused", "close wallet1"], "The late open closes what it opened and starts no feed")
    }

    func testTheFeedStopsBeforeTheTeardownMakesItsLastCalls() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        await lifecycle.shutdown { wallet in
            for _ in 0 ..< 2000 where !recorder.events.contains("feed ended \(wallet)") {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            recorder.record("teardown \(wallet)")
        }

        let events = recorder.events
        XCTAssertLessThan(
            events.firstIndex(of: "feed ended wallet1") ?? .max, events.firstIndex(of: "teardown wallet1") ?? -1,
            "No receive runs while the teardown withdraws"
        )
    }

    func testTheOpenWalletComesWithTheAttemptItOpenedInWhileATeardownRuns() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        await lifecycle.shutdown { _ in
            // A start asked for meanwhile makes the next start's attempt; the closing wallet keeps its ended one.
            _ = await lifecycle.currentAttempt()
            let open = await lifecycle.openWallet()
            XCTAssertEqual(open?.0, "wallet1")
            XCTAssertEqual(open?.1.isCurrent, false)
        }

        let closed = await lifecycle.openWallet()
        XCTAssertNil(closed)
    }

    func testOverlappingShutdownsTearTheWalletDownOnceBeforeItCloses() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        async let first: Void = lifecycle.shutdown { recorder.record("teardown \($0)") }
        async let second: Void = lifecycle.shutdown { recorder.record("teardown \($0)") }
        _ = await (first, second)

        let events = recorder.events
        XCTAssertEqual(events.filter { $0.hasPrefix("teardown") }, ["teardown wallet1"])
        XCTAssertLessThan(
            events.firstIndex(of: "teardown wallet1") ?? .max, events.firstIndex(of: "close wallet1") ?? -1,
            "The wallet closes only after its teardown"
        )
    }

    func testWipeRemovesTheStoreOnlyAfterTheFeedEnded() async throws {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await waitUntil { recorder.events.contains("feed wallet1") }

        try await lifecycle.wipe()

        // The feed may end before or after the wallet's close returns, but always before the store goes.
        XCTAssertEqual(recorder.events.last, "remove store")
        XCTAssertEqual(
            Set(recorder.events.dropLast()), ["marker wallet1", "feed wallet1", "opened", "close wallet1", "feed ended wallet1"]
        )
    }

    func testAWipeThatCannotDeleteTheStoreFails() async throws {
        let lifecycle = makeLifecycle(Recorder(), failRemoval: true)

        do {
            try await lifecycle.wipe()
            XCTFail("A store left on disk fails the wipe")
        } catch is CocoaError {}
    }

    func testAStartAfterShutdownOpensAgainAndAStartWhileOpenDoesNothing() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await lifecycle.start()
        await lifecycle.shutdown()
        await lifecycle.start()

        let wallet = await lifecycle.wallet
        XCTAssertEqual(wallet, "wallet2")
        XCTAssertEqual(recorder.events.filter { $0.hasPrefix("marker") || $0.hasPrefix("close") }, [
            "marker wallet1", "close wallet1", "marker wallet2",
        ])
        await lifecycle.shutdown()
    }

    func testOpeningSignalsOnceAndAStartWithNothingToOpenDoesNot() async {
        let recorder = Recorder()
        let lifecycle = makeLifecycle(recorder)
        await lifecycle.start()
        await lifecycle.start()
        XCTAssertEqual(recorder.events.filter { $0 == "opened" }.count, 1)
        await lifecycle.shutdown()

        let empty = Recorder()
        let nothing = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in nil },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {},
            opened: { empty.record("opened") }
        ))
        await nothing.start()
        XCTAssertEqual(empty.events, [])
    }

    // MARK: - Signer takeover

    private struct OpenFailed: Error {}

    @MainActor
    func testShutdownClearsThePendingTakeover() async {
        let lifecycle = makeLifecycle(Recorder())
        let takeover = PaykitSignerTakeover()
        takeover.ask(identity: "pubkyA")

        await PaykitWalletService.shutdown(lifecycle, takeover: takeover)

        XCTAssertFalse(takeover.isPending)
        let next = await lifecycle.currentAttempt()
        takeover.approve(attempt: next)
        XCTAssertFalse(takeover.takeApproval(identity: "pubkyA", attempt: next))
    }

    @MainActor
    func testAStartQueuedBehindAnotherKeepsTheAnswersCountedWhenItWasAskedFor() async {
        let seen = OSAllocatedUnfairLock<[PaykitWalletService.AnswerCounts?]>(initialState: [])
        let (opened, openStarted) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseOpen) = AsyncStream.makeStream(of: Void.self)
        let (entered, secondEntered) = AsyncStream.makeStream(of: Void.self)
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in
                let isFirst = seen.withLock { $0.append(PaykitWalletService.answerCountsAtStart); return $0.count == 1 }
                if isFirst {
                    openStarted.yield()
                    for await _ in release {
                        break
                    }
                }
                return nil
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))
        let starts = PaykitWalletStarts()
        let restore = PaykitWalletRestore()
        let takeover = PaykitSignerTakeover()
        let firstCounts = PaykitWalletService.beginCountingAnswers(starts: starts, restore: restore, takeover: takeover)
        let first = Task { await PaykitWalletService.$answerCountsAtStart.withValue(firstCounts) { await lifecycle.start() } }
        for await _ in opened {
            break
        }
        takeover.decline()
        let askedFor = PaykitWalletService.beginCountingAnswers(starts: starts, restore: restore, takeover: takeover)
        let second = Task {
            secondEntered.yield()
            await PaykitWalletService.$answerCountsAtStart.withValue(askedFor) { await lifecycle.start() }
        }
        for await _ in entered {
            break
        }

        // A no and a Later, while the second start waits behind the first one's open.
        takeover.decline()
        restore.dismissNamingKey()
        releaseOpen.yield()
        await first.value
        await second.value

        XCTAssertEqual(seen.withLock { $0 }, [
            PaykitWalletService.AnswerCounts(declines: 0, namingKeyDismissals: 0),
            PaykitWalletService.AnswerCounts(declines: 1, namingKeyDismissals: 0),
        ], "Each open reads the answers counted when its start was asked for")
    }

    @MainActor
    func testAWipeClearsATakeoverAnOpenUnderWayAsked() async throws {
        let takeover = PaykitSignerTakeover()
        let (opened, openStarted) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseOpen) = AsyncStream.makeStream(of: Void.self)
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in
                openStarted.yield()
                for await _ in release {
                    break
                }
                await takeover.ask(identity: "pubkyA")
                return nil
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))
        let opening = Task { await lifecycle.start() }
        for await _ in opened {
            break
        }

        let wiping = Task { try await PaykitWalletService.wipe(lifecycle, takeover: takeover) }
        while takeover.declines == 0 {
            await Task.yield()
        }
        releaseOpen.yield()
        try await wiping.value
        await opening.value

        XCTAssertFalse(takeover.isPending, "The question the open asked during the wipe goes too")
    }

    @MainActor
    func testShutdownDropsAYesGivenBeforeIt() async {
        let lifecycle = makeLifecycle(Recorder())
        let takeover = PaykitSignerTakeover()
        let attempt = await lifecycle.currentAttempt()
        takeover.ask(identity: "pubkyA")
        takeover.approve(attempt: attempt)

        await PaykitWalletService.shutdown(lifecycle, takeover: takeover)

        XCTAssertFalse(takeover.isPending)
        XCTAssertFalse(takeover.takeApproval(identity: "pubkyA", attempt: attempt))
    }

    @MainActor
    func testAnOpenThatFailsBeforeEnrollingLeavesNoYes() async {
        let opens = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                _ = opens.opening(attempt)
                throw OpenFailed()
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))
        let takeover = PaykitSignerTakeover()
        takeover.ask(identity: "pubkyA")

        await PaykitWalletService.confirmSignerTakeover(lifecycle, takeover: takeover)

        let attempt = await lifecycle.currentAttempt()
        XCTAssertTrue(opens.attempt === attempt)
        XCTAssertFalse(takeover.isPending)
        XCTAssertFalse(takeover.takeApproval(identity: "pubkyA", attempt: attempt))
    }

    @MainActor
    func testAYesWithNoQuestionOpenStartsNothing() async {
        let opens = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                _ = opens.opening(attempt)
                return "wallet"
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))
        let takeover = PaykitSignerTakeover()
        takeover.ask(identity: "pubkyA")
        await PaykitWalletService.shutdown(lifecycle, takeover: takeover)

        await PaykitWalletService.confirmSignerTakeover(lifecycle, takeover: takeover)

        XCTAssertNil(opens.attempt, "A yes after the shutdown cleared the question opens nothing")
        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)
    }

    @MainActor
    func testAnEnrollmentThatRanAcrossANoDoesntAskAgain() {
        let takeover = PaykitSignerTakeover()
        let declines = takeover.declines
        takeover.decline()

        takeover.ask(identity: "pubkyA", unlessDeclinedSince: declines)
        XCTAssertFalse(takeover.isPending)

        takeover.ask(identity: "pubkyA", unlessDeclinedSince: takeover.declines)
        XCTAssertTrue(takeover.isPending)
        takeover.clearQuestion()
        XCTAssertFalse(takeover.isPending)
    }

    func testAStartInAnAttemptAShutdownEndedOpensNothing() async {
        let opens = Recorder()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { attempt in
                _ = opens.opening(attempt)
                return "wallet"
            },
            close: { _ in },
            feed: { _, _ in },
            removeStore: {}
        ))
        let attempt = await lifecycle.currentAttempt()

        await lifecycle.shutdown()
        await lifecycle.start(in: attempt)

        XCTAssertNil(opens.attempt)
        let wallet = await lifecycle.wallet
        XCTAssertNil(wallet)
    }
}

final class PaykitWalletServiceTests: XCTestCase {
    private final class RestoreStateStore: PaykitEnrollmentStateStore, @unchecked Sendable {
        var state: PaykitEnrollmentState?
        var refusesSave = false

        func load() throws -> PaykitEnrollmentState? {
            state
        }

        func save(_ state: PaykitEnrollmentState) throws {
            if refusesSave {
                throw CancellationError()
            }
            self.state = state
        }
    }

    private final class RestoreRecords: @unchecked Sendable {
        var data: Data?
        var ledger: [String: PaykitOutcomeRank]?
        var closed: [String] = []

        private(set) lazy var storage = PaykitWalletBackupRecord.Storage(load: { self.data }, save: { self.data = $0 })
    }

    private let backup = PaykitWalletBackup(appId: "0a", state: "AQ==", outcomes: ["a": .paid])

    @discardableResult
    private func restore(
        _ state: String = "AQ==",
        attempt: PaykitOpenAttempt = PaykitOpenAttempt(),
        stateStore: RestoreStateStore = RestoreStateStore(),
        records: RestoreRecords = RestoreRecords(),
        questions: PaykitWalletRestore? = nil,
        open: (Data, Data) async throws -> String
    ) async throws -> String {
        let restored = PaykitWalletBackup(appId: backup.appId, state: state, outcomes: backup.outcomes)
        return try await PaykitWalletService.restore(
            PaykitWalletBackupRecord(backup: restored, restorePending: true),
            open: open,
            close: { records.closed.append($0) },
            stateStore: stateStore,
            identity: "pk",
            attempt: attempt,
            restoreLedger: { records.ledger = $0 },
            recordStorage: records.storage,
            questions: questions
        )
    }

    func testARestoreKeepsItsMarkerLedgerAndBackup() async throws {
        let stateStore = RestoreStateStore()
        let records = RestoreRecords()

        let wallet = try await restore(stateStore: stateStore, records: records) { appId, bytes in
            XCTAssertEqual(appId, Data([0x0A]))
            XCTAssertEqual(bytes, Data([1]))
            return "wallet"
        }

        XCTAssertEqual(wallet, "wallet")
        XCTAssertEqual(stateStore.state?.appId, Data([0x0A]))
        XCTAssertEqual(stateStore.state?.identity, "pk")
        XCTAssertEqual(records.ledger, ["a": .paid])
        XCTAssertEqual(try PaykitWalletBackupRecord.load(from: records.storage), PaykitWalletBackupRecord(backup: backup))
        XCTAssertEqual(records.closed, [])
    }

    func testARestoreThatFailsAfterTheOpenShutsTheWalletDown() async {
        let stateStore = RestoreStateStore()
        stateStore.refusesSave = true
        let records = RestoreRecords()

        do {
            try await restore(stateStore: stateStore, records: records) { _, _ in "wallet" }
            XCTFail("expected the marker save to fail")
        } catch is CancellationError {} catch {
            XCTFail("unexpected \(error)")
        }

        XCTAssertEqual(records.closed, ["wallet"])
        XCTAssertNil(records.data, "The backup still waits")
    }

    func testABackupWhoseBytesCantBeReadRestoresNothing() async {
        do {
            try await restore("not base64") { _, _ in
                XCTFail("Nothing opens")
                return "wallet"
            }
            XCTFail("expected the backup to be refused")
        } catch let WalletError.InvalidInput(field) {
            XCTAssertEqual(field, "backup")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testARestoreForAnEndedAttemptOpensNothing() async {
        let attempt = PaykitOpenAttempt()
        attempt.end()
        do {
            try await restore(attempt: attempt) { _, _ in
                XCTFail("Nothing opens")
                return "wallet"
            }
            XCTFail("expected the ended attempt to stop the restore")
        } catch is CancellationError {} catch {
            XCTFail("unexpected \(error)")
        }
    }

    @MainActor
    func testABackupNamingKeyTheDispatchRefusesIsAskedAbout() async {
        let questions = PaykitWalletRestore()
        do {
            try await restore(questions: questions) { _, _ in throw WalletError.Recovery(failure: PaykitFakeFailure(code: "backup_naming_key")) }
            XCTFail("expected the refusal")
        } catch WalletError.Recovery {} catch {
            XCTFail("unexpected \(error)")
        }

        XCTAssertEqual(questions.question, .namingKey)
    }

    func testAcknowledgesOnlyThroughTheLeadingHandledEvents() {
        let handled = WalletEvent(id: Data([1]), owners: [], data: .account(event: .renewalSeen))
        let alsoHandled = WalletEvent(id: Data([2]), owners: [], data: .other)
        let unhandled = WalletEvent(id: Data([3]), owners: [], data: .account(event: .recordEditsHeld(protocols: [], acceptsChanged: false)))
        let later = WalletEvent(id: Data([4]), owners: [], data: .other)

        XCTAssertEqual(PaykitWalletService.lastHandledId([handled, alsoHandled, unhandled, later]), Data([2]))
        XCTAssertNil(PaykitWalletService.lastHandledId([unhandled, handled]))
    }

    func testAnOwnRecordConflictIsRaisedAsANoticeAndNeverHoldsAcknowledgement() {
        let conflict = WalletEvent(id: Data([1]), owners: [], data: .account(event: .ownRecordConflict(updatedAtMs: 1)))
        let other = WalletEvent(id: Data([2]), owners: [], data: .other)

        XCTAssertTrue(PaykitWalletService.isOwnRecordConflict(conflict))
        XCTAssertFalse(PaykitWalletService.isOwnRecordConflict(other))
        XCTAssertEqual(PaykitWalletService.lastHandledId([conflict, other]), Data([2]))
    }

    func testAStoppedFeedBacksOffEvenWithMoreEventsWaiting() {
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: true, more: true), .backOff)
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: true, more: false), .backOff)
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: false, more: true), .readAgain)
        XCTAssertEqual(PaykitWalletService.feedStep(stopped: false, more: false), .waitForMore)
    }

    func testAClosedFeedForgetsItsReadsAndAResetEndsItsWait() async throws {
        let reads = PaykitFeedReads()
        reads.opened(identity: "identity")
        reads.read()
        XCTAssertEqual(reads.lastReadIdentity, "identity")
        reads.closed()
        XCTAssertNil(reads.lastReadIdentity)
        reads.read()
        XCTAssertNil(reads.lastReadIdentity, "A closed wallet's feed reads under no identity")

        let waker = PaykitFeedWaker<Int>()
        let started = expectation(description: "wait started")
        let pending = Task {
            try await waker.wait {
                started.fulfill()
                try await Task.sleep(for: .seconds(3600))
                return 1
            }
        }
        await fulfillment(of: [started], timeout: 5)
        waker.reset()
        let ended = try await pending.value
        XCTAssertNil(ended, "A reset ends the wait in progress")
        let fresh = try await waker.wait { 2 }
        XCTAssertEqual(fresh, 2, "The next wait starts its own rather than joining the closed wallet's")

        waker.wake()
        waker.reset()
        let afterPendingWake = try await waker.wait { 3 }
        XCTAssertEqual(afterPendingWake, 3, "A reset clears a pending wake")
    }

    func testACancelledFeedEndsItsWait() async throws {
        let waker = PaykitFeedWaker<Int>()
        let started = expectation(description: "wait started")
        let pending = Task {
            try await waker.wait {
                started.fulfill()
                try? await Task.sleep(for: .seconds(3600))
                return 1
            }
        }
        await fulfillment(of: [started], timeout: 5)
        pending.cancel()
        let ended = try await pending.value
        XCTAssertNil(ended, "A cancel ends the wait though the wallet call ignores it")

        let fresh = PaykitFeedWaker<Int>()
        fresh.wake()
        let called = expectation(description: "the wallet call runs")
        called.isInverted = true
        let cancelledFirst = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fresh.wait {
                called.fulfill()
                return 2
            }
        }
        let early = try await cancelledFirst.value
        XCTAssertNil(early, "A task cancelled before it waits doesn't wait")
        await fulfillment(of: [called], timeout: 0.2)
        let woken = try await fresh.wait { 3 }
        XCTAssertNil(woken, "The cancelled wait left the pending wake for the next one")
    }

    func testAWakeEndsTheFeedsWaitOrItsNextOne() async throws {
        let waker = PaykitFeedWaker<Int>()
        let quiet = try await waker.wait { 1 }
        XCTAssertEqual(quiet, 1, "With no wake the wait's own result comes back")

        let started = expectation(description: "wait started")
        let (answer, answers) = AsyncStream.makeStream(of: Int.self)
        let pending = Task {
            try await waker.wait {
                started.fulfill()
                for await value in answer {
                    return value
                }
                return 0
            }
        }
        await fulfillment(of: [started], timeout: 5)
        waker.wake()
        let woken = try await pending.value
        XCTAssertNil(woken, "A wake ends a running wait")

        let joined = Task { try await waker.wait { 3 } }
        // Lets the next wait start while the ended one still runs.
        try await Task.sleep(for: .milliseconds(200))
        answers.yield(2)
        let joinedValue = try await joined.value
        XCTAssertEqual(joinedValue, 2, "The next wait joins the one still running rather than starting another")

        waker.wake()
        let early = try await waker.wait { 4 }
        XCTAssertNil(early, "A wake with no wait running ends the next one")
        let next = try await waker.wait { 5 }
        XCTAssertEqual(next, 5, "Only once")
    }

    func testOpeningClearsAStoreThatIsNotThisIdentitysLiveWallet() {
        let marker = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: "pubkyA",
            scopes: PaykitSdkEnrollmentSteps.scopes.recordKey
        )
        typealias Reset = PaykitWalletService.StoreReset
        func reset(_ state: PaykitEnrollmentState?, _ identity: String = "pubkyA", store: Bool = true, database: Bool = true) -> Reset {
            PaykitWalletService.storeReset(state: state, identity: identity, storeExists: store, databaseExists: database)
        }

        XCTAssertEqual(reset(marker), Reset())
        XCTAssertEqual(reset(nil), Reset(removeStore: true))
        XCTAssertEqual(reset(nil, store: false, database: false), Reset())
        XCTAssertEqual(reset(marker, "pubkyB"), Reset(removeStore: true, dropMarker: true))
        var legacy = marker
        legacy.identity = nil
        XCTAssertEqual(reset(legacy), Reset(removeStore: true, dropMarker: true))
        var payOnly = marker
        payOnly.scopes = WalletScopes(pay: true).recordKey
        XCTAssertEqual(reset(payOnly), Reset(removeStore: true, dropMarker: true))
        var withoutScopes = marker
        withoutScopes.scopes = nil
        XCTAssertEqual(reset(withoutScopes), Reset(removeStore: true, dropMarker: true))
        XCTAssertEqual(reset(marker, database: false), Reset(removeStore: true, dropMarker: true))
        XCTAssertEqual(reset(marker, store: false, database: false), Reset(dropMarker: true))
    }

    func testTheWalletOpensOnlyForAnIdentityBitkitHoldsTheKeyOf() {
        XCTAssertEqual(PaykitWalletService.heldSecretKeyHex(isLinkedFromRing: false, storedKey: { "key" }), "key")
        XCTAssertNil(PaykitWalletService.heldSecretKeyHex(isLinkedFromRing: true, storedKey: { "key" }), "A pubky linked from Ring")
        XCTAssertNil(PaykitWalletService.heldSecretKeyHex(isLinkedFromRing: false, storedKey: { nil }), "No stored key")
        XCTAssertNil(PaykitWalletService.heldSecretKeyHex(isLinkedFromRing: false, storedKey: { "" }), "An empty stored key")
    }

    func testAHomeserverDeleteSucceedsOnlyOnceTheFileIsGone() async {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        func delete(failing failure: Error, remaining: @escaping () throws -> Data?) async -> HomeserverError? {
            let homeserver = PaykitHomeserver(
                sessionSecret: { _ in "secret" },
                deleteOwnFile: { _, _ in throw failure },
                getOwnFile: { _, _ in try remaining() }
            )
            do {
                try await homeserver.delete(identity: identity, path: "/pub/paykit/file")
                return nil
            } catch {
                return error as? HomeserverError ?? .Unavailable
            }
        }
        let notFound = PubkyError.FetchFailed(reason: "404")

        let gone = await delete(failing: notFound) { nil }
        XCTAssertNil(gone, "A file that isn't there was deleted")
        let stillThere = await delete(failing: notFound) { Data("x".utf8) }
        XCTAssertEqual(stillThere, .Timeout, "A file still there failed to delete")
        let unreadable = await delete(failing: notFound) { throw PubkyError.Transport(reason: "") }
        XCTAssertEqual(unreadable, .Timeout, "A file that can't be read may still be there")
        let refused = await delete(failing: PubkyError.Refused(reason: "")) { nil }
        XCTAssertEqual(refused, .Refused, "A refusal is the answer even with the file gone")
        let cancelled = await delete(failing: CancellationError()) { nil }
        XCTAssertEqual(cancelled, .Timeout, "A cancelled delete is not a success")
    }

    func testAHomeserverReadOfTheSignedInIdentityGoesThroughItsSession() async throws {
        let identity = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        func read(_ result: @escaping () throws -> Data?) -> PaykitHomeserver {
            PaykitHomeserver(sessionSecret: { _ in "secret" }, getOwnFile: { secret, path in
                XCTAssertEqual(secret, "secret")
                XCTAssertEqual(path, "/pub/paykit/file")
                return try result()
            })
        }

        let found = try await read { Data("x".utf8) }.get(identity: identity, path: "/pub/paykit/file")
        XCTAssertEqual(found, Data("x".utf8))
        let missing = try await read { nil }.get(identity: identity, path: "/pub/paykit/file")
        XCTAssertNil(missing)
        do {
            _ = try await read { throw PubkyError.Transport(reason: "") }.get(identity: identity, path: "/pub/paykit/file")
            XCTFail("A read that could not reach the homeserver returned")
        } catch {
            XCTAssertEqual(error as? HomeserverError, .Unavailable)
        }
    }

    func testHomeserverWritesThatMayHaveAppliedAreTimeouts() {
        guard case .Timeout = PaykitHomeserver.writeError(PubkyError.Transport(reason: "")) else { return XCTFail("Transport write") }
        guard case .Timeout = PaykitHomeserver.writeError(CancellationError()) else { return XCTFail("unexpected write error") }
        guard case .Refused = PaykitHomeserver.writeError(PubkyError.Refused(reason: "")) else { return XCTFail("Refused write") }
        guard case .Unavailable = PaykitHomeserver.readError(PubkyError.Transport(reason: "")) else { return XCTFail("Transport read") }
        let overLimit = PubkyError.InvalidInput(reason: "fetch Pubky file: response exceeds 5242880 bytes")
        guard case .TooLarge = PaykitHomeserver.readError(overLimit) else { return XCTFail("over-limit read") }
        guard case .Refused = PaykitHomeserver.readError(PubkyError.InvalidInput(reason: "bad path")) else { return XCTFail("invalid read") }
    }
}
