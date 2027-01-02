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

    func testOnlyPaykitsAnswerThatTheSignerRemovedTheAppProvesARemoval() {
        func failure(_ code: String) -> PaykitFakeFailure {
            PaykitFakeFailure(code: code)
        }
        XCTAssertTrue(PaykitWalletService.isRemoved(WalletError.NeedsUser(failure: failure("app_removed"))))
        let errors: [Error] = [
            // Also from a Dispatch set back to an older state, or one that lost the identity, and after the app's own leave.
            WalletError.Recovery(failure: failure("dispatch_not_current")), WalletError.Recovery(failure: failure("gone")),
            WalletError.Recovery(failure: failure("left")),
            WalletError.OutcomeUnknown(failure: failure("dispatch_not_current")),
            // Dispatch lost data, or stopped the wallet for a recovery.
            WalletError.Recovery(failure: failure("recovery_required")), WalletError.Recovery(failure: failure("own_recovery_required")),
            WalletError.Recovery(failure: failure("dispatch_recovery_required")), WalletError.Recovery(failure: failure("stopped")),
            // Another copy of the app took over.
            WalletError.Recovery(failure: failure("paused")),
            // No connection, or no answer.
            WalletError.RetryLater(failure: failure("transport_no_connection")), WalletError.OutcomeUnknown(failure: failure("outcome_unknown")),
            HomeserverError.Unavailable, URLError(.notConnectedToInternet), CancellationError(),
            // Another answer that needs the user.
            WalletError.NeedsUser(failure: failure("identity_unconfirmed")), WalletError.NeedsUser(failure: failure("backup_unusable")),
            // Another installation signs, or this phone's own store fails.
            WalletError.NotSigner, WalletError.SignerRestoreRequired, WalletError.Closed, WalletError.Storage(failure: .Unknown),
        ]
        for error in errors {
            XCTAssertFalse(PaykitWalletService.isRemoved(error), "\(error)")
        }
    }

    // MARK: - The kept removal

    func testSigningInTakesRingsApprovalWhereBitkitHasNoAppOrRingTookItBack() throws {
        func needsApproval(
            _ pubky: String = PaykitRingRemovalTests.pubky, _ change: (inout PaykitEnrollmentState) -> Void = { _ in }
        ) throws -> Bool {
            var state = marker()
            state.ringSession = nil
            change(&state)
            return try PaykitRingRemoval.needsApproval(for: pubky, store: MemoryStateStore(state))
        }

        XCTAssertTrue(try needsApproval { $0.appId = nil; $0.isSignedElsewhere = true })
        XCTAssertTrue(try needsApproval { $0.appId = nil; $0.isSignedElsewhere = true; $0.wasRefusedWithoutApp = true })
        XCTAssertTrue(try needsApproval { $0.ringSessionEnded = true; $0.removedAppId = $0.appId })

        XCTAssertFalse(try needsApproval { $0.ringSession = "session" }, "Approved")
        XCTAssertFalse(try needsApproval { $0.ringSessionEnded = true }, "Approved, and signed out since")
        XCTAssertFalse(try needsApproval { $0.ringSessionEnded = true; $0.isSignedElsewhere = true })
        XCTAssertFalse(try needsApproval { $0.isSignedElsewhere = true }, "Bitkit enrolled it itself before Ring took over")
        XCTAssertFalse(
            try needsApproval {
                $0.appId = nil
                $0.isSignedElsewhere = true
                $0.replaced = .init(reference: Data([9]), appId: Data([4]))
            },
            "Its backup may bring it back"
        )
        XCTAssertFalse(try needsApproval(), "Bitkit signs for it")
        XCTAssertFalse(try needsApproval(Self.otherPubky) { $0.isSignedElsewhere = true })
        XCTAssertFalse(try PaykitRingRemoval.needsApproval(for: Self.pubky, store: MemoryStateStore(nil)))
    }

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
        XCTAssertNil(next.state?.ringSession)
        XCTAssertEqual(next.state?.isRingApproved, true)

        next.save(marker(appId: 5))
        XCTAssertFalse(try PaykitRingRemoval.stands(for: Self.pubky, store: next), "Ring approved Bitkit again, under a new App ID")
    }

    /// Bitkit enrolled it itself, with the pubky's own key that Ring shares.
    func testARemovedAppRingDidNotApproveStaysUnapproved() throws {
        var enrolled = marker()
        enrolled.ringSession = nil
        let store = MemoryStateStore(enrolled)

        XCTAssertTrue(try PaykitRingRemoval.keep(appId: Data([4]), adopted: Self.ring, store: store))

        XCTAssertEqual(store.state?.isRemoved, true)
        XCTAssertEqual(store.state?.isRingApproved, false)
    }

    func testAccessTakenBackWithoutAnAppStandsUntilANewApproval() throws {
        var refused = marker()
        (refused.appId, refused.ringSession) = (nil, nil)
        let store = MemoryStateStore(refused)
        XCTAssertFalse(try PaykitRingRemoval.keepWithoutApp(adopted: Self.ring, store: store), "Ring doesn't manage it")
        try store.noteSigner(isElsewhere: true)
        let managed = store.state
        XCTAssertFalse(try PaykitRingRemoval.keepWithoutApp(adopted: nil, store: store), "A pubky made in Bitkit")
        XCTAssertFalse(try PaykitRingRemoval.keepWithoutApp(adopted: (Self.ring.sourceApp, Self.otherPubky), store: store))
        XCTAssertEqual(store.state, managed)

        XCTAssertTrue(try PaykitRingRemoval.keepWithoutApp(adopted: Self.ring, store: store))

        // As a later launch reads it.
        let encoded = try JSONEncoder().encode(XCTUnwrap(store.state))
        let next = try MemoryStateStore(JSONDecoder().decode(PaykitEnrollmentState.self, from: encoded))
        XCTAssertTrue(try PaykitRingRemoval.stands(for: Self.pubky, store: next))
        XCTAssertFalse(try PaykitRingRemoval.stands(for: Self.otherPubky, store: next))

        next.save(marker())
        XCTAssertFalse(try PaykitRingRemoval.stands(for: Self.pubky, store: next), "Ring approved Bitkit")
        XCTAssertFalse(try PaykitRingRemoval.keepWithoutApp(adopted: Self.ring, store: next), "It has an app by now")
    }

    func testOnlyTheApprovalThatEndedIsKeptAsRemoved() throws {
        let store = MemoryStateStore(marker())

        XCTAssertFalse(try PaykitRingRemoval.keep(appId: Data([3]), adopted: Self.ring, store: store), "An earlier approval's wallet")
        XCTAssertFalse(try PaykitRingRemoval.keep(appId: Data([4]), adopted: nil, store: store), "A pubky made in Bitkit")
        let other = (sourceApp: Self.ring.sourceApp, pubky: Self.otherPubky)
        XCTAssertFalse(try PaykitRingRemoval.keep(appId: Data([4]), adopted: other, store: store))

        XCTAssertEqual(store.state, marker())
    }

    /// The keychain's marker, with a newer approval that another thread saves once this one read the marker.
    private struct OvertakenStateStore: PaykitEnrollmentStateStore {
        let base = KeychainPaykitEnrollmentStateStore()
        let newer: PaykitEnrollmentState
        let saved = DispatchSemaphore(value: 0)

        func load() throws -> PaykitEnrollmentState? {
            let state = try base.load()
            Thread.detachNewThread {
                try? base.save(newer)
                saved.signal()
            }
            _ = saved.wait(timeout: .now() + 0.2)
            return state
        }

        func save(_ state: PaykitEnrollmentState) throws {
            try base.save(state)
        }

        func changing<T>(_ change: () throws -> T) throws -> T {
            try base.changing(change)
        }
    }

    func testAnApprovalThatIsSavedWhileTheMarkerChangesStands() throws {
        try isolateKeychain(.paykitEnrollment)
        let newer = marker(appId: 5)
        let changes: [(String, (inout PaykitEnrollmentState) -> Void, (OvertakenStateStore) throws -> Void)] = [
            ("a removal", { _ in }, { _ = try PaykitRingRemoval.keep(appId: Data([4]), adopted: Self.ring, store: $0) }),
            ("access taken back without an app", { $0.appId = nil }, { _ = try PaykitRingRemoval.keepWithoutApp(adopted: Self.ring, store: $0) }),
            ("no app in the place of an unreadable one", { $0.appId = nil; $0.replaced = .init(reference: Data([9]), appId: Data([4])) }, {
                _ = try $0.waitForRing()
            }),
            ("who signs", { _ in }, { try $0.noteSigner(isElsewhere: true) }),
            ("a new app at once", { _ in }, { _ = try $0.enrollAnew(insteadOf: Data([4])) }),
            ("a sign-out", { $0.ringSession = "ring" }, { _ = try $0.endRingSession(of: Self.pubky) }),
            ("the first read", { $0.awaitsFirstRead = true }, { try $0.feedWasRead() }),
            ("the reconciliation", { $0.awaitsReconciliation = true }, { try $0.wasReconciled() }),
        ]
        for (name, prepare, change) in changes {
            var old = marker()
            prepare(&old)
            let store = OvertakenStateStore(newer: newer)
            try store.save(old)

            try change(store)

            // Saved right after the change at the latest.
            for _ in 0 ..< 100 where try store.base.load() != newer {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertEqual(try store.base.load(), newer, name)
        }
    }

    /// A write of a start can change the marker, whose store writes in the same start.
    func testAStartsOwnWriteMayChangeTheMarker() throws {
        try isolateKeychain(.paykitEnrollment)
        try KeychainPaykitEnrollmentStateStore().save(marker())
        let attempt = PaykitOpenAttempt()
        let store = PaykitAttemptStateStore(base: KeychainPaykitEnrollmentStateStore(), attempt: attempt)

        try attempt.write { try store.noteSigner(isElsewhere: true) }

        XCTAssertEqual(try store.load()?.isSignedElsewhere, true)
        attempt.end()
        XCTAssertThrowsError(try store.noteSigner(isElsewhere: false)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try store.load()?.isSignedElsewhere, true)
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

    func testANewApprovalStillKnowsThePaymentsAndDecisionsMadeBeforeTheRemoval() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-removed-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let (storage, next, ended) = (
            root.appendingPathComponent("paykit"), root.appendingPathComponent("paykit-ring"), root.appendingPathComponent("ended")
        )
        try fileManager.createDirectory(at: next, withIntermediateDirectories: true)
        func journal(_ directory: URL) -> PaykitMethodJournalFile {
            PaykitMethodJournalFile(url: directory.appendingPathComponent(PaykitMethodJournalFile.live.url.lastPathComponent))
        }
        func checks(_ directory: URL) -> PaykitPaymentChecks {
            PaykitPaymentChecks(url: directory.appendingPathComponent(PaykitPaymentChecks.live.url.lastPathComponent))
        }
        let paid = PaykitMethodAttempt(
            attemptId: "paid", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1, state: .paid
        )
        let open = PaykitPaymentCheck(attemptId: "open", requestHash: Data([1]), activity: nil)
        try journal(storage).save([paid])
        try checks(storage).save(open)
        try Data("sdk".utf8).write(to: PaykitWalletStore.databaseUrl(in: storage))
        // Which requests are left to the user, and which accepted Allowances to tell about.
        let decisions = [PaykitStateFile<PaykitAutomaticPaymentState>.live.url, PaykitStateFile<PaykitAllowanceState>.live.url]
            .map(\.lastPathComponent)
        for file in decisions {
            try Data(file.utf8).write(to: storage.appendingPathComponent(file))
        }

        try PaykitRingRemoval.setStoreAside(of: marker(removed: true), for: (Self.pubky, next), storage: storage, ended: ended)

        XCTAssertEqual(try journal(next).load(), [paid])
        XCTAssertEqual(checks(next).all(), [open])
        for file in decisions {
            XCTAssertEqual(try Data(contentsOf: next.appendingPathComponent(file)), Data(file.utf8), file)
        }
        XCTAssertFalse(fileManager.fileExists(atPath: PaykitWalletStore.databaseUrl(in: next).path), "The removed app's own store stays")
        let old = ended.appendingPathComponent("04")
        XCTAssertEqual(try journal(old).load(), [paid])
        XCTAssertTrue(fileManager.fileExists(atPath: PaykitWalletStore.databaseUrl(in: old).path))
    }

    /// The approval came in the place of an app whose files are gone by now, as where Bitkit was closed in the middle.
    func testWhatANextAppHasAlreadyStaysWhereNothingComesInItsPlace() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-next-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: root) }
        let (storage, next, ended) = (
            root.appendingPathComponent("paykit"), root.appendingPathComponent("paykit-ring"), root.appendingPathComponent("ended")
        )
        let paid = PaykitMethodAttempt(
            attemptId: "paid", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1, state: .paid
        )
        func journal(_ directory: URL) -> PaykitMethodJournalFile {
            PaykitMethodJournalFile(url: directory.appendingPathComponent(PaykitMethodJournalFile.live.url.lastPathComponent))
        }
        try journal(storage).save([paid])
        try PaykitRingRemoval.setStoreAside(of: marker(removed: true), for: (Self.pubky, next), storage: storage, ended: ended)
        var enrolling = marker()
        (enrolling.reference, enrolling.appId) = (Data([9]), nil)

        try PaykitRingRemoval.setStoreAside(of: enrolling, for: (Self.pubky, next), storage: storage, ended: ended)

        XCTAssertEqual(try journal(next).load(), [paid])

        // One that goes on in place takes nothing over that an earlier call, for whatever pubky, was cut short with.
        try journal(ended.appendingPathComponent("next")).save([paid])
        try fileManager.createDirectory(at: storage, withIntermediateDirectories: true)
        try PaykitRingRemoval.setStoreAside(of: marker(appId: 5), for: (Self.pubky, storage), storage: storage, ended: ended)
        XCTAssertEqual(try journal(storage).load(), [])
    }

    /// Whatever ended the app before. Paykit tells the next one nothing of its payments and can list their requests as open.
    func testAPaymentThatWasNotFinishedStaysOneToCheckForEveryNextAppOfThePubky() throws {
        let fileManager = FileManager.default
        let request = PaykitIncomingRequest.ID(request: RequestId(payee: Data([1]), requestHash: Data([0xAB])))
        var unfinished = PaykitMethodAttempt(
            attemptId: "unfinished", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1,
            state: .submitting
        )
        unfinished.paysFor = request.journalKey
        for (name, change) in [
            ("removed", { $0.removedAppId = $0.appId }), ("not removed", { _ in }), ("without an app", { $0.appId = nil }),
            ("its store can't be read", { $0.appId = nil; $0.replaced = .init(reference: Data([9]), appId: Data([4])) }),
        ] as [(String, (inout PaykitEnrollmentState) -> Void)] {
            for isInPlace in [false, true] {
                let root = fileManager.temporaryDirectory.appendingPathComponent("paykit-next-\(UUID().uuidString)")
                defer { try? fileManager.removeItem(at: root) }
                let (storage, ended) = (root.appendingPathComponent("paykit"), root.appendingPathComponent("ended"))
                let next = isInPlace ? storage : root.appendingPathComponent("paykit-ring")
                func journal(_ directory: URL) -> PaykitMethodJournalFile {
                    PaykitMethodJournalFile(url: directory.appendingPathComponent(PaykitMethodJournalFile.live.url.lastPathComponent))
                }
                func checks(_ directory: URL) -> [PaykitPaymentCheck] {
                    PaykitPaymentChecks(url: directory.appendingPathComponent(PaykitPaymentChecks.live.url.lastPathComponent)).all()
                }
                try fileManager.createDirectory(at: next, withIntermediateDirectories: true)
                try journal(storage).save([unfinished])
                try Data("damaged".utf8).write(to: PaykitWalletStore.databaseUrl(in: storage))
                var old = marker()
                change(&old)

                // A sign-in that goes on after Bitkit was closed comes here again.
                for _ in 0 ..< 2 {
                    try PaykitRingRemoval.setStoreAside(of: old, for: (Self.pubky, next), storage: storage, ended: ended)

                    XCTAssertEqual(try? journal(next).load(), [unfinished], "\(name), in place: \(isInPlace)")
                    XCTAssertEqual(checks(next).map(\.requestHash), [Data([0xAB])], "\(name), in place: \(isInPlace)")
                    XCTAssertFalse(fileManager.fileExists(atPath: PaykitWalletStore.databaseUrl(in: next).path), "\(name)")
                }
                let kept = try fileManager.subpathsOfDirectory(atPath: ended.path)
                let database = PaykitWalletStore.databaseUrl(in: storage).lastPathComponent
                XCTAssertEqual(kept.filter { $0.hasSuffix("/\(database)") }.count, 1, "\(name), in place: \(isInPlace)")
            }
        }
    }
}
