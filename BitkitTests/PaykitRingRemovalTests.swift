@testable import Bitkit
import BitkitCore
import Paykit
import XCTest

final class PaykitRingRemovalTests: XCTestCase {
    private static let pubky = "pubky" + String(repeating: "y", count: 52)
    private static let otherPubky = "pubky" + String(repeating: "b", count: 52)
    private static let ring = (sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: String(repeating: "y", count: 52))

    private final class MemoryStateStore: PaykitEnrollmentStateStore {
        var state: PaykitEnrollmentState?

        init(_ state: PaykitEnrollmentState?) {
            self.state = state
        }

        func load() -> PaykitEnrollmentState? {
            state
        }

        func save(_ state: PaykitEnrollmentState) {
            self.state = state
        }
    }

    private func marker(appId: UInt8 = 4, removed: Bool = false) -> PaykitEnrollmentState {
        PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([appId]), identity: Self.pubky, scopes: "pay",
            ringSession: "session", removedAppId: removed ? Data([appId]) : nil
        )
    }

    // MARK: - What proves a removal

    func testNoOutageAndNoLostDataProvesARemoval() {
        func failure(_ code: String) -> PaykitFakeFailure {
            PaykitFakeFailure(code: code)
        }
        let errors: [Error] = [
            // The app isn't current, which a renewal under way says too.
            WalletError.Recovery(failure: failure("dispatch_not_current")),
            WalletError.OutcomeUnknown(failure: failure("dispatch_not_current")),
            // Dispatch lost data, or stopped the wallet for a recovery.
            WalletError.Recovery(failure: failure("recovery_required")), WalletError.Recovery(failure: failure("own_recovery_required")),
            WalletError.Recovery(failure: failure("dispatch_recovery_required")), WalletError.Recovery(failure: failure("stopped")),
            // No connection, or no answer.
            WalletError.RetryLater(failure: failure("transport_no_connection")), WalletError.OutcomeUnknown(failure: failure("outcome_unknown")),
            HomeserverError.Unavailable, URLError(.notConnectedToInternet), CancellationError(),
            // Another installation signs, or this phone's own store fails.
            WalletError.NotSigner, WalletError.SignerRestoreRequired, WalletError.Closed, WalletError.Storage(failure: .Unknown),
        ]
        for error in errors {
            XCTAssertFalse(PaykitWalletService.isRemoved(.error(error)), "\(error)")
        }
        for event in [AccountEvent.identityUpdated, .left, .accountGone, .accountBack] {
            XCTAssertFalse(PaykitWalletService.isRemoved(.event(.account(event: event))), "\(event)")
        }
    }

    // MARK: - The kept removal

    func testARemovalStandsForItsPubkyUntilANewApproval() throws {
        let store = MemoryStateStore(marker())
        XCTAssertFalse(try PaykitRingRemoval.stands(for: Self.pubky, store: store))

        XCTAssertTrue(try PaykitRingRemoval.keep(appId: Data([4]), adopted: Self.ring, store: store))

        // As a later launch reads it.
        let encoded = try JSONEncoder().encode(XCTUnwrap(store.state))
        let next = try MemoryStateStore(JSONDecoder().decode(PaykitEnrollmentState.self, from: encoded))
        XCTAssertTrue(try PaykitRingRemoval.stands(for: Self.pubky, store: next))
        XCTAssertTrue(try PaykitRingRemoval.stands(for: Self.ring.pubky, store: next))
        XCTAssertFalse(try PaykitRingRemoval.stands(for: Self.otherPubky, store: next))
        XCTAssertFalse(try PaykitRingRemoval.stands(for: nil, store: next))

        next.save(marker(appId: 5))
        XCTAssertFalse(try PaykitRingRemoval.stands(for: Self.pubky, store: next), "Ring approved Bitkit again, under a new App ID")
    }

    func testOnlyTheApprovalThatEndedIsKeptAsRemoved() throws {
        let store = MemoryStateStore(marker())

        XCTAssertFalse(try PaykitRingRemoval.keep(appId: Data([3]), adopted: Self.ring, store: store), "An earlier approval's wallet")
        XCTAssertFalse(try PaykitRingRemoval.keep(appId: Data([4]), adopted: nil, store: store), "A pubky made in Bitkit")
        let other = (sourceApp: Self.ring.sourceApp, pubky: Self.otherPubky)
        XCTAssertFalse(try PaykitRingRemoval.keep(appId: Data([4]), adopted: other, store: store))

        XCTAssertEqual(store.state, marker())
    }

    func testAMarkerSavedBeforeRemovalsWereKeptIsNotRemoved() throws {
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(marker())) as? [String: Any])
        saved["removedAppId"] = nil
        let decoded = try JSONDecoder().decode(PaykitEnrollmentState.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertFalse(decoded.isRemoved)
    }

    func testAStandingRemovalAsksRing() {
        XCTAssertTrue(PaykitWalletService.isManagedElsewhere(PaykitRingRemoval.RemovedByRing()))
    }

    // MARK: - The old store

    func testTheStoreOfARemovedApprovalIsSetAsideForTheNextOne() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-removed-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let (storage, ended) = (root.appendingPathComponent("paykit"), root.appendingPathComponent("ended"))
        let kept = ended.appendingPathComponent("04/file")
        func write(_ content: String) throws {
            try fileManager.createDirectory(at: storage, withIntermediateDirectories: true)
            try Data(content.utf8).write(to: storage.appendingPathComponent("file"))
        }
        try write("old")

        try PaykitRingRemoval.setStoreAside(of: marker(), storage: storage, ended: ended)
        try PaykitRingRemoval.setStoreAside(of: nil, storage: storage, ended: ended)
        XCTAssertFalse(fileManager.fileExists(atPath: ended.path), "Only a removed approval's")

        try PaykitRingRemoval.setStoreAside(of: marker(removed: true), storage: storage, ended: ended)
        XCTAssertEqual(try Data(contentsOf: kept), Data("old".utf8))
        XCTAssertFalse(fileManager.fileExists(atPath: storage.path))

        // A sign-in that goes on after Bitkit was closed comes here again.
        try PaykitRingRemoval.setStoreAside(of: marker(removed: true), storage: storage, ended: ended)
        try write("later")
        try PaykitRingRemoval.setStoreAside(of: marker(removed: true), storage: storage, ended: ended)
        XCTAssertEqual(try Data(contentsOf: kept), Data("old".utf8))
    }
}
