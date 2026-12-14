@testable import Bitkit
import BitkitCore
import Paykit
import XCTest

final class PaykitWalletStoreTests: XCTestCase {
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
            return "wallet"
        }
    }

    private final class MemoryStateStore: PaykitEnrollmentStateStore {
        var state: PaykitEnrollmentState?

        func load() throws -> PaykitEnrollmentState? {
            state
        }

        func save(_ state: PaykitEnrollmentState) throws {
            self.state = state
        }
    }

    private func flow(_ steps: FakeSteps, _ stateStore: MemoryStateStore) -> PaykitEnrollmentFlow<FakeSteps> {
        var counter: UInt8 = 0
        return PaykitEnrollmentFlow(steps: steps, stateStore: stateStore, clientId: "bitkit.to", random: { count in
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
        let fresh = PaykitEnrollmentFlow(steps: steps, stateStore: stateStore, clientId: "bitkit.to", random: { count in
            counter += 1
            return Data(repeating: counter, count: count)
        })
        _ = try await enroll(fresh)

        XCTAssertNotEqual(stateStore.state?.reference, firstReference)
        XCTAssertEqual(steps.references.count, 2)
    }
}

final class PaykitWalletServiceTests: XCTestCase {
    func testAcknowledgesOnlyThroughTheLeadingHandledEvents() {
        let handled = WalletEvent(id: Data([1]), owners: [], data: .account(event: .renewalSeen))
        let alsoHandled = WalletEvent(id: Data([2]), owners: [], data: .other)
        let unhandled = WalletEvent(id: Data([3]), owners: [], data: .account(event: .ownRecordConflict(updatedAtMs: 1)))
        let later = WalletEvent(id: Data([4]), owners: [], data: .other)

        XCTAssertEqual(PaykitWalletService.lastHandledId([handled, alsoHandled, unhandled, later]), Data([2]))
        XCTAssertNil(PaykitWalletService.lastHandledId([unhandled, handled]))
    }

    func testHomeserverWritesThatMayHaveAppliedAreTimeouts() {
        guard case .Timeout = PaykitHomeserver.writeError(PubkyError.Transport(reason: "")) else { return XCTFail("Transport write") }
        guard case .Timeout = PaykitHomeserver.writeError(CancellationError()) else { return XCTFail("unexpected write error") }
        guard case .Refused = PaykitHomeserver.writeError(PubkyError.Refused(reason: "")) else { return XCTFail("Refused write") }
        guard case .Unavailable = PaykitHomeserver.readError(PubkyError.Transport(reason: "")) else { return XCTFail("Transport read") }
    }
}
