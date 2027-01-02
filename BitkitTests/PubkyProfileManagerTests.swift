@testable import Bitkit
import enum BitkitCore.PubkyError
import struct BitkitCore.PubkyGrantSession
import struct BitkitCore.PubkyProfileSnapshot
import Combine
import os
import enum Paykit.WalletError
import UIKit
import XCTest

final class PubkyProfileManagerTests: XCTestCase {
    private enum RingAdoptionTeardown {
        case reset
        case signOut
    }

    /// Teardowns reach the live session service and Paykit wallet only through these seams, so no test drives them.
    override func setUp() async throws {
        try await super.setUp()
        await TeardownSeams.stub()
    }

    override func tearDown() async throws {
        await TeardownSeams.restore()
        try await super.tearDown()
    }

    @MainActor
    func testEveryTeardownHoldsTheGateUntilTheSessionIsGone() async throws {
        let events = TeardownEvents()
        PubkyProfileManager.beginProfileTeardown = { events.record("begin") }
        PubkyProfileManager.stopPaykitWallet = { _ in events.record("stop") }
        PubkyProfileManager.endProfileTeardown = { events.record("end") }
        PubkyProfileManager.askForV01Removal = { events.record("ask for \($0)") }
        let identity = "pubky" + String(repeating: "y", count: 52)

        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            manager.publicKey = identity
            manager.authState = .authenticated
            try await manager.signOut(performSessionCleanup: { events.record("cleanup") })
        }
        XCTAssertEqual(
            events.take(), ["ask for \(identity)", "begin", "stop", "cleanup", "end"],
            "The removal of the v0.1 endpoints is noted first"
        )

        PubkyProfileManager.startPaykitWallet = { events.record("start") }
        try await withEmptyIdentityStorage {
            await XCTAssertThrowsErrorAsync {
                try await PubkyProfileManager().signOut(performSessionCleanup: { throw KeychainError.failedToDelete })
            }
        }
        XCTAssertEqual(
            events.take(), ["begin", "stop", "end", "start"],
            "A failed sign-out still opens the gate, and the wallet opens again to publish its endpoints"
        )

        await PubkyProfileManager().discardAbandonedSessionForTesting(
            revokeSessionAccess: { events.record("revoke") },
            forgetSessionAccess: { events.record("forget") }
        )
        XCTAssertEqual(events.take(), ["begin", "stop", "revoke", "end"])

        await PubkyProfileManager.clearLocalState(
            forgetSessionAccess: { events.record("forget") },
            clearAppState: { events.record("clear") }
        )
        XCTAssertEqual(events.take(), ["begin", "stop", "forget", "clear", "end"])
    }

    @MainActor
    func testRecoveryModeClosesThePaykitWalletAndOpensNone() async {
        defer { PaykitWalletService.isRecoveryModeShown = false }
        let closed = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        PaykitWalletService.isRecoveryModeShown = true
        await fulfillment(of: [closed], timeout: 5)
        let allowedDuring = await PaykitWalletService.allowsOpen()
        PaykitWalletService.isRecoveryModeShown = false
        let allowedAfter = await PaykitWalletService.allowsOpen()

        XCTAssertFalse(allowedDuring, "A session restored in Recovery Mode opens no wallet")
        XCTAssertTrue(allowedAfter)
    }

    @MainActor
    func testAProfileDeletionClosesThePaykitWalletsOneOpenGate() async throws {
        let manager = PubkyProfileManager()
        let allowedBefore = await PaykitWalletService.allowsOpen()
        XCTAssertTrue(allowedBefore)
        let started = expectation(description: "Deletion started")
        let (resume, continuation) = AsyncStream<Void>.makeStream()
        let deletion = Task {
            try await manager.performProfileDeletion {
                started.fulfill()
                for await _ in resume {}
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let allowedDuring = await PaykitWalletService.allowsOpen()
        continuation.finish()
        try await deletion.value
        let allowedAfter = await PaykitWalletService.allowsOpen()

        XCTAssertFalse(allowedDuring, "No start, from any caller, opens the wallet of the identity being deleted")
        XCTAssertTrue(allowedAfter)
    }

    @MainActor
    func testOnlyAProfileDeletionEndsThePaykitAppForGood() async throws {
        var deletions: [Bool] = []
        PubkyProfileManager.beginProfileTeardown = {}
        PubkyProfileManager.stopPaykitWallet = { deletions.append($0) }
        PubkyProfileManager.endProfileTeardown = {}

        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            try await manager.signOut {}
            try await manager.performProfileDeletion {
                try await manager.signOutOrForget(allowDuringProfileDeletion: true, forgetSessionAccess: {}, signOutRestored: {})
            }
        }

        XCTAssertEqual(deletions, [false, true])
    }

    @MainActor
    func testAFailedSignOutStartsThePaykitWalletItStoppedAgain() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        let savedStop = PubkyProfileManager.stopPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
            PubkyProfileManager.stopPaykitWallet = savedStop
        }
        var events: [String] = []
        PubkyProfileManager.startPaykitWallet = { events.append("start") }
        PubkyProfileManager.stopPaykitWallet = { _ in events.append("stop") }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated

        await XCTAssertThrowsErrorAsync {
            try await manager.signOut { throw PubkyServiceError.authFailed("revoke failed") }
        }

        XCTAssertEqual(events, ["stop", "start"], "The revoke failed, so the identity keeps its wallet")
    }

    @MainActor
    func testAnIdentityClearedDuringTheDeletionIsOwedNoWalletStart() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated

        await XCTAssertThrowsErrorAsync {
            try await manager.performProfileDeletion {
                try? await manager.signOutOrForget(allowDuringProfileDeletion: true) { throw PubkyServiceError.authFailed("revoke failed") }
                await PubkyProfileManager.clearLocalState(forgetSessionAccess: {}, clearAppState: {})
                throw PubkyServiceError.identityChanged
            }
        }

        XCTAssertEqual(starts, 0, "A wallet reset cleared the identity, so the deletion's end starts no wallet for it")
    }

    @MainActor
    func testASignOutThatSucceedsAfterAFailedOneInsideADeletionCancelsTheQueuedStart() async throws {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }

        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            manager.publicKey = "pubky" + String(repeating: "y", count: 52)
            manager.authState = .authenticated
            try await manager.performProfileDeletion {
                try? await manager.signOutOrForget(allowDuringProfileDeletion: true) { throw PubkyServiceError.authFailed("revoke failed") }
                try await manager.signOutOrForget(allowDuringProfileDeletion: true) {}
            }
        }

        XCTAssertEqual(starts, 0, "The second sign-out ended the identity, so the deletion's end starts no wallet for it")
    }

    @MainActor
    func testASecondSignOutStartedDuringTheFirstRunsAfterItAndOwesNoWalletStart() async throws {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }

        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            manager.publicKey = "pubky" + String(repeating: "y", count: 52)
            manager.authState = .authenticated
            let events = TeardownEvents()
            let revoking = expectation(description: "The first sign-out is revoking")
            let (release, releaseSink) = AsyncStream<Void>.makeStream()

            let first = Task {
                try await manager.signOut {
                    events.record("first")
                    revoking.fulfill()
                    for await _ in release {}
                }
            }
            await fulfillment(of: [revoking], timeout: 2)
            let second = Task {
                try await manager.signOut {
                    events.record("second")
                    throw PubkyServiceError.authFailed("revoke failed")
                }
            }
            for _ in 0 ..< 20 {
                await Task.yield()
            }
            XCTAssertEqual(events.take(), ["first"], "The second sign-out waits for the first to end before it starts")

            releaseSink.finish()
            try await first.value
            await XCTAssertThrowsErrorAsync { try await second.value }

            XCTAssertEqual(events.take(), ["second"])
        }

        XCTAssertEqual(starts, 0, "The first cleared the identity, so the second's failure starts no wallet for it")
    }

    @MainActor
    func testASignOutAskedDuringAResetRunsAfterItAndOwesNoWalletStart() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let events = TeardownEvents()
        let forgetting = expectation(description: "The reset is forgetting the session")
        let (release, releaseSink) = AsyncStream<Void>.makeStream()

        let reset = Task {
            await PubkyProfileManager.clearLocalState(forgetSessionAccess: {
                events.record("reset")
                forgetting.fulfill()
                for await _ in release {}
            }, clearAppState: {})
        }
        await fulfillment(of: [forgetting], timeout: 2)
        let signOut = Task {
            try await manager.signOut {
                events.record("sign-out")
                throw PubkyServiceError.authFailed("revoke failed")
            }
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertEqual(events.take(), ["reset"], "The sign-out waits for the reset to end before it starts")

        releaseSink.finish()
        await reset.value
        _ = try? await signOut.value

        XCTAssertEqual(events.take(), ["sign-out"])
        XCTAssertEqual(starts, 0, "The reset cleared the identity first, so the sign-out's failure starts no wallet")
    }

    @MainActor
    func testASignOutWaitingBehindAnAbandonedSessionDiscardOwesNoWalletStart() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let events = TeardownEvents()
        let revoking = expectation(description: "The discard is revoking")
        let (release, releaseSink) = AsyncStream<Void>.makeStream()

        let discard = Task {
            await manager.discardAbandonedSessionForTesting(revokeSessionAccess: {
                events.record("discard")
                revoking.fulfill()
                for await _ in release {}
            }, forgetSessionAccess: {})
        }
        await fulfillment(of: [revoking], timeout: 2)
        let signOut = Task {
            try await manager.signOut {
                events.record("sign-out")
                throw PubkyServiceError.authFailed("revoke failed")
            }
        }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        XCTAssertEqual(events.take(), ["discard"], "The sign-out waits for the discard to end before it starts")

        releaseSink.finish()
        await discard.value
        _ = try? await signOut.value

        XCTAssertEqual(events.take(), ["sign-out"])
        XCTAssertEqual(starts, 0, "The discard ended the session first, so the sign-out's failure starts no wallet")
    }

    @MainActor
    func testAnAbandonedSessionDiscardEndsTheSessionItRanOn() async {
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let session = manager.currentSession
        XCTAssertNotNil(session)

        await manager.discardAbandonedSessionForTesting(revokeSessionAccess: {}, forgetSessionAccess: {})

        XCTAssertNotEqual(manager.currentSession, session, "Work started on the discarded session sees it end, as after any teardown")
    }

    @MainActor
    func testASignOutWaitingBehindADiscardThatOnlyForgotTheSessionOwesNoWalletStart() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let forgetting = expectation(description: "The discard is forgetting the session")
        let (release, releaseSink) = AsyncStream<Void>.makeStream()

        let discard = Task {
            await manager.discardAbandonedSessionForTesting(revokeSessionAccess: {
                throw PubkyServiceError.authFailed("revoke failed")
            }, forgetSessionAccess: {
                forgetting.fulfill()
                for await _ in release {}
            })
        }
        await fulfillment(of: [forgetting], timeout: 2)
        let signOut = Task { try await manager.signOut { throw PubkyServiceError.authFailed("revoke failed") } }
        await Task.yield()
        releaseSink.finish()
        await discard.value
        _ = try? await signOut.value

        XCTAssertEqual(starts, 0, "Forgetting the session cleared it too, so the waiting sign-out's failure starts no wallet")
    }

    @MainActor
    func testASignOutAskedWhileADiscardEndsItsTeardownOwesNoWalletStart() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let ending = expectation(description: "The discard is ending its teardown")
        let (release, releaseSink) = AsyncStream<Void>.makeStream()
        var ends = 0
        // Only the discard's end of teardown suspends; the sign-out's runs straight through.
        PubkyProfileManager.endProfileTeardown = {
            ends += 1
            guard ends == 1 else { return }
            ending.fulfill()
            for await _ in release {}
        }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated

        let discard = Task { await manager.discardAbandonedSessionForTesting(revokeSessionAccess: {}, forgetSessionAccess: {}) }
        await fulfillment(of: [ending], timeout: 2)
        // Asked while the discard's teardown ends: the discard has not counted its clear yet.
        let signOut = Task { try await manager.signOut { throw PubkyServiceError.authFailed("revoke failed") } }
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        releaseSink.finish()
        await discard.value
        _ = try? await signOut.value

        XCTAssertEqual(ends, 2)
        XCTAssertEqual(starts, 0, "The discard cleared the session before the sign-out ran, so its failure starts no wallet")
    }

    @MainActor
    func testAResetCancelledWhileItWaitsForASignOutRunsNoTeardown() async {
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let events = TeardownEvents()
        let revoking = expectation(description: "The sign-out is revoking")
        let (release, releaseSink) = AsyncStream<Void>.makeStream()

        let signOut = Task {
            try await manager.signOut {
                revoking.fulfill()
                for await _ in release {}
                throw PubkyServiceError.authFailed("revoke failed")
            }
        }
        await fulfillment(of: [revoking], timeout: 2)
        let reset = Task {
            await PubkyProfileManager.clearLocalState(forgetSessionAccess: { events.record("forget") }, clearAppState: {
                events.record("clear")
            })
        }
        await Task.yield()
        reset.cancel()
        releaseSink.finish()
        _ = try? await signOut.value
        await reset.value

        XCTAssertEqual(events.take(), [], "A wipe that gave up waiting leaves no teardown to run later")
    }

    @MainActor
    func testASignOutInsideADeletionQueuedBehindAResetOwesNoWalletStart() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let events = TeardownEvents()

        await XCTAssertThrowsErrorAsync {
            try await manager.performProfileDeletion {
                let forgetting = self.expectation(description: "The reset is forgetting the session")
                let (release, releaseSink) = AsyncStream<Void>.makeStream()
                let reset = Task {
                    await PubkyProfileManager.clearLocalState(forgetSessionAccess: {
                        events.record("reset")
                        forgetting.fulfill()
                        for await _ in release {}
                    }, clearAppState: {})
                }
                await self.fulfillment(of: [forgetting], timeout: 2)
                let asked = self.expectation(description: "The sign-out is asked for")
                let signOut = Task {
                    asked.fulfill()
                    try await manager.signOutOrForget(allowDuringProfileDeletion: true) {
                        events.record("sign-out")
                        throw PubkyServiceError.authFailed("revoke failed")
                    }
                }
                await self.fulfillment(of: [asked], timeout: 2)
                XCTAssertEqual(events.take(), ["reset"], "The deletion's sign-out waits for the reset")
                releaseSink.finish()
                await reset.value
                _ = try? await signOut.value
                XCTAssertEqual(events.take(), ["sign-out"])
                throw PubkyServiceError.identityChanged
            }
        }

        XCTAssertEqual(starts, 0, "The reset cleared the identity first, so the deletion's end starts no wallet for it")
    }

    /// The identity it was asked for is gone by the time its own turn comes.
    @MainActor
    func testASignOutThatWaitedForARestoreWhileAResetRanStartsNoWallet() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let manager = RecoveryProfileManager()
        let restoring = expectation(description: "The restore is under way")
        let (restoreEnd, restoreEnds) = AsyncStream<Void>.makeStream()
        let restore = Task {
            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                restoring.fulfill()
                for await _ in restoreEnd {}
                return .restorationFailed
            }
        }
        await fulfillment(of: [restoring], timeout: 2)
        let asked = expectation(description: "The sign-out is asked for")
        let signOut = Task {
            asked.fulfill()
            try await manager.signOutOrForget(
                allowDuringProfileDeletion: false, deadline: .now + .seconds(3600),
                forgetSessionAccess: { throw PubkyServiceError.authFailed("not forgotten") }, signOutRestored: {}
            )
        }
        await fulfillment(of: [asked], timeout: 2)

        await PubkyProfileManager.clearLocalState(forgetSessionAccess: {}, clearAppState: {})
        restoreEnds.finish()
        await restore.value
        await XCTAssertThrowsErrorAsync { try await signOut.value }

        XCTAssertEqual(starts, 0)
    }

    @MainActor
    func testASignOutOutsideADeletionIsRefusedAtOnceWhileOneRuns() async {
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let events = TeardownEvents()

        await XCTAssertThrowsErrorAsync {
            try await manager.performProfileDeletion {
                let revoking = self.expectation(description: "The deletion's sign-out is revoking")
                let (release, releaseSink) = AsyncStream<Void>.makeStream()
                let deletionSignOut = Task {
                    try await manager.signOutOrForget(allowDuringProfileDeletion: true) {
                        revoking.fulfill()
                        for await _ in release {}
                        throw PubkyServiceError.authFailed("revoke failed")
                    }
                }
                await self.fulfillment(of: [revoking], timeout: 2)
                let other = Task {
                    do {
                        try await manager.signOut { events.record("ran") }
                        events.record("signed out")
                    } catch PubkyServiceError.identityChanged {
                        events.record("refused")
                    } catch {
                        events.record("failed")
                    }
                }
                for _ in 0 ..< 20 {
                    await Task.yield()
                }
                XCTAssertEqual(events.take(), ["refused"], "Refused at once, not queued behind the deletion's sign-out")
                releaseSink.finish()
                _ = try? await deletionSignOut.value
                await other.value
                throw PubkyServiceError.identityChanged
            }
        }

        XCTAssertEqual(events.take(), [], "The refused sign-out never ran")
    }

    @MainActor
    func testAFailedSignOutInsideADeletionStartsTheWalletOnceTheDeletionEnds() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var deletionInFlightAtStart: [Bool] = []
        PubkyProfileManager.startPaykitWallet = { deletionInFlightAtStart.append(PubkyProfileManager.isProfileDeletionInFlight) }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated

        await XCTAssertThrowsErrorAsync {
            try await manager.performProfileDeletion {
                try await manager.signOutOrForget(allowDuringProfileDeletion: true) { throw PubkyServiceError.authFailed("revoke failed") }
            }
        }

        XCTAssertEqual(deletionInFlightAtStart, [false], "The wallet starts once, after the deletion's gate has lifted")
    }

    @MainActor
    func testARestoreWhileSignedInRetriesThePaykitOpen() async {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated

        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .noSession }

        XCTAssertEqual(starts, 1)
    }

    @MainActor
    func testProfileDeletionPausesAutomaticWorkWithoutEndingTheSession() async throws {
        for outcome in ["success", "failure", "cancellation"] {
            let manager = PubkyProfileManager()
            manager.publicKey = "pubky" + String(repeating: "y", count: 52)
            manager.authState = .authenticated
            let session = try XCTUnwrap(manager.currentSession)
            let started = expectation(description: "Deletion started")
            let (resume, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            let deletion = Task {
                try await manager.performProfileDeletion {
                    started.fulfill()
                    for await _ in resume {}
                    XCTAssertEqual(manager.currentSession, session)
                    if outcome == "failure" {
                        throw KeychainError.failedToDelete
                    }
                    try Task.checkCancellation()
                }
            }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertNil(manager.automaticPaykitSession, outcome)
            XCTAssertEqual(manager.currentSession, session, "Explicit cleanup retains its session")
            if outcome == "cancellation" {
                deletion.cancel()
            }
            continuation.finish()
            do {
                try await deletion.value
                XCTAssertEqual(outcome, "success")
            } catch {
                XCTAssertNotEqual(outcome, "success")
                if outcome == "cancellation" {
                    XCTAssertTrue(error is CancellationError)
                }
            }
            XCTAssertEqual(manager.automaticPaykitSession, session, outcome)
        }
    }

    @MainActor
    func testEndingDeletionDoesNotRestoreAnEndedOrChangedSession() async throws {
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let original = manager.automaticPaykitSession
        try await manager.performProfileDeletion {
            manager.publicKey = "pubky" + String(repeating: "o", count: 52)
            XCTAssertNil(manager.automaticPaykitSession)
        }
        XCTAssertNotEqual(manager.automaticPaykitSession, original)
        try await manager.performProfileDeletion { manager.authState = .idle }
        XCTAssertNil(manager.automaticPaykitSession)
    }

    @MainActor
    func testProfileDeletionRefusesIdentityChangesBeforeTheyTouchSessionState() async throws {
        try await withEmptyIdentityStorage {
            UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
            for mutation in ["adoption", "creation", "disconnect", "restore"] {
                let manager = PubkyProfileManager()
                manager.publicKey = "pubky" + String(repeating: "y", count: 52)
                manager.authState = .authenticated
                let session = try XCTUnwrap(manager.currentSession)

                try await manager.performProfileDeletion {
                    try Task.checkCancellation()
                    do {
                        switch mutation {
                        case "adoption":
                            _ = try await manager.adoptRingIdentity(
                                pubky: String(repeating: "o", count: 52),
                                loadSecret: { _, _ in
                                    XCTFail("Deletion must reject adoption before reading another identity")
                                    return nil
                                }
                            )
                        case "creation":
                            try await manager.createIdentity(name: "Replacement", bio: "", links: [], loadStoredSecretKey: {
                                XCTFail("Deletion must reject creation before loading credentials")
                                throw CancellationError()
                            })
                        case "disconnect":
                            try await manager.signOut(performSessionCleanup: {
                                XCTFail("An unrelated disconnect must not enter deletion's session")
                                throw CancellationError()
                            })
                        default:
                            try await PubkyProfileManager.restoreSessionBackupState(
                                nil,
                                deleteKeychainValue: { _ in XCTFail("Deletion must retain its credentials") },
                                removeOwnSharedRecords: { XCTFail("Deletion must retain its shared identity") },
                                forgetSessionAccess: { XCTFail("Deletion must reject restore before ending its session") }
                            )
                        }
                        XCTFail("Identity mutation must be rejected: \(mutation)")
                    } catch {
                        guard case PubkyServiceError.identityChanged = error else {
                            XCTFail("Unexpected error for \(mutation): \(error)")
                            return
                        }
                    }
                    XCTAssertEqual(manager.currentSession, session, mutation)
                }
                XCTAssertEqual(manager.currentSession, session, mutation)
                XCTAssertFalse(manager.isDeletingProfile, mutation)
            }
        }
    }

    @MainActor
    func testProfileDeletionDoesNotOverlapSessionInitialization() async throws {
        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            let started = expectation(description: "Session initialization started")
            let (resume, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            let initialization = Task {
                await manager.initialize {
                    started.fulfill()
                    for await _ in resume {}
                    return .noSession
                }
            }
            await fulfillment(of: [started], timeout: 2)
            do {
                try await manager.performProfileDeletion { XCTFail("Deletion must wait for session initialization") }
                XCTFail("Expected deletion to be refused")
            } catch PubkyServiceError.identityChanged {}
            continuation.finish()
            await initialization.value
            try await manager.performProfileDeletion {
                await manager.initialize {
                    XCTFail("Session initialization must wait for deletion")
                    return .noSession
                }
            }
            let resumed = expectation(description: "Session initialization resumed")
            await manager.initialize {
                resumed.fulfill()
                return .noSession
            }
            await fulfillment(of: [resumed], timeout: 2)
        }
    }

    @MainActor
    func testDefaultProfileDeletionKeepsOwnershipUntilItsAdmittedWriteDrains() async throws {
        try await withEmptyIdentityStorage {
            for outcome in ["failure", "cancellation", "ownerChanged"] {
                let original = "pubky" + String(repeating: "y", count: 52)
                let started = expectation(description: "Profile delete admitted")
                let (resume, continuation) = AsyncStream<Void>.makeStream()
                defer { continuation.finish() }
                let manager = PubkyProfileManager(profileDeleter: { expectedIdentity in
                    XCTAssertEqual(expectedIdentity, original)
                    started.fulfill()
                    for await _ in resume {}
                    if outcome == "failure" {
                        throw URLError(.notConnectedToInternet)
                    }
                })
                manager.publicKey = original
                manager.authState = .authenticated
                let session = try XCTUnwrap(manager.currentSession)
                let deletion = Task { try await manager.deleteProfile() }
                await fulfillment(of: [started], timeout: 5)
                XCTAssertTrue(manager.isDeletingProfile)
                let overlapRejected = expectation(description: "Overlapping deletion refused")
                let overlappingDeletion = Task {
                    do {
                        try await manager.deleteProfile()
                        XCTFail("A separate deletion must not share another call's admission")
                    } catch PubkyServiceError.identityChanged {
                    } catch {
                        XCTFail("Unexpected overlapping-deletion error: \(error)")
                    }
                    overlapRejected.fulfill()
                }
                await fulfillment(of: [overlapRejected], timeout: 2)
                if outcome == "cancellation" {
                    deletion.cancel()
                }
                if outcome == "ownerChanged" {
                    manager.publicKey = "pubky" + String(repeating: "o", count: 52)
                }
                do {
                    _ = try await manager.adoptRingIdentity(pubky: original, loadSecret: { _, _ in
                        XCTFail("Replacement must wait for admitted deletion to drain")
                        return nil
                    })
                    XCTFail("Expected adoption to be refused")
                } catch PubkyServiceError.identityChanged {
                } catch {
                    XCTFail("Unexpected adoption error during deletion: \(error)")
                }
                XCTAssertTrue(manager.isDeletingProfile, "Cancellation must not release admitted work")
                continuation.finish()
                await overlappingDeletion.value
                do {
                    try await deletion.value
                    XCTFail("Expected deletion to stop before signing out")
                } catch {
                    switch outcome {
                    case "failure": XCTAssertTrue(error is URLError)
                    case "cancellation": XCTAssertTrue(error is CancellationError)
                    default:
                        guard case PubkyServiceError.identityChanged = error else {
                            return XCTFail("Expected stale deletion to be refused, got \(error)")
                        }
                    }
                }
                XCTAssertFalse(manager.isDeletingProfile)
                if outcome != "ownerChanged" {
                    XCTAssertEqual(manager.currentSession, session)
                }
                var readSecret = false
                do {
                    _ = try await manager.adoptRingIdentity(pubky: XCTUnwrap(manager.publicKey), loadSecret: { _, _ in
                        readSecret = true
                        return nil
                    })
                    XCTFail("The fixture has no Ring credential")
                } catch PubkyServiceError.authFailed {}
                XCTAssertTrue(readSecret, "Identity admission resumes after deletion drains")
            }
        }
    }

    @MainActor
    func testProfileDeletionRequiresAcknowledgedCompletionBeforeSignOut() async throws {
        try await withEmptyIdentityStorage {
            let errors: [NSError?] = [
                nil,
                NSError(domain: "ProfileDeleteFixture", code: 404,
                        userInfo: [NSLocalizedDescriptionKey: "Delete failed: HTTP 404 Not Found at session endpoint"]),
                NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoSuchFile.rawValue),
            ]
            for failure in errors {
                let manager = PubkyProfileManager(profileDeleter: { _ in
                    if let failure {
                        throw failure
                    }
                })
                manager.publicKey = "pubky" + String(repeating: "y", count: 52)
                manager.authState = .authenticated
                let session = try XCTUnwrap(manager.currentSession)

                do {
                    try await manager.deleteProfile()
                    XCTAssertNil(failure, "An unavailable profile does not confirm its deletion")
                } catch {
                    XCTAssertEqual((error as NSError).domain, failure?.domain)
                    XCTAssertEqual((error as NSError).code, failure?.code)
                }

                XCTAssertEqual(manager.currentSession, failure == nil ? nil : session)
                XCTAssertFalse(manager.isDeletingProfile)
            }
        }
    }

    @MainActor
    func testAProfileWithARunningSubscriptionIsNotDeleted() async throws {
        try await withEmptyIdentityStorage {
            let refusals: [PaykitContactsError] = [
                .activeSubscription(endsAt: nil), .activeSubscription(endsAt: Date(timeIntervalSince1970: 2_000_000_000)), .subscriptionsToEnd,
            ]
            for refusal in refusals {
                let manager = PubkyProfileManager(
                    profileDeleter: { _ in XCTFail("A refused deletion must not reach profile storage") },
                    requireDeletable: { _ in throw refusal }
                )
                manager.publicKey = "pubky" + String(repeating: "y", count: 52)
                manager.authState = .authenticated
                let session = try XCTUnwrap(manager.currentSession)

                do {
                    try await manager.deleteProfile { XCTFail("A refused deletion keeps the contacts") }
                    XCTFail("Expected the deletion to be refused")
                } catch {
                    XCTAssertEqual(error as? PaykitContactsError, refusal)
                }

                XCTAssertEqual(manager.currentSession, session)
                XCTAssertFalse(manager.isDeletingProfile)
            }
        }
    }

    @MainActor
    func testADeletionKeepsTheProfileWhileTheListsCantBeTakenBack() async throws {
        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager(
                profileDeleter: { _ in XCTFail("The profile's files stay") },
                requireDeletable: { _ in },
                takeBackLists: { throw PaykitRequestsError.walletUnavailable }
            )
            manager.publicKey = "pubky" + String(repeating: "y", count: 52)
            manager.authState = .authenticated
            let session = try XCTUnwrap(manager.currentSession)

            do {
                try await manager.deleteProfile { XCTFail("The contacts stay") }
                XCTFail("Expected the deletion to fail")
            } catch {}

            XCTAssertEqual(manager.currentSession, session)
        }
    }

    @MainActor
    func testADeletionThatFailsAtTheProfileGivesTheListsAgain() async throws {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer { PubkyProfileManager.startPaykitWallet = savedStart }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer { PubkyProfileManager.publishPublicEndpoints = publish }
        var publishing: [Bool] = []
        PubkyProfileManager.publishPublicEndpoints = { publishing.append(PaykitPublicEndpoints.isPublishing(isEnabled: true)) }
        // Also when the deletion is cancelled while the lists go out.
        for isCancelled in [false, true] {
            (starts, publishing) = (0, [])
            try await withEmptyIdentityStorage {
                UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
                UserDefaults.standard.set(false, forKey: "pubky_profile_deletion")
                let steps = OSAllocatedUnfairLock(initialState: [String]())
                let manager = PubkyProfileManager(
                    profileDeleter: { _ in
                        steps.withLock { $0.append("profile") }
                        throw PubkyServiceError.sessionNotActive
                    },
                    requireDeletable: { _ in },
                    takeBackLists: {
                        steps.withLock { $0.append("lists back") }
                        if isCancelled {
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                    },
                    giveListsAgain: { steps.withLock { $0.append("lists again") } }
                )
                manager.publicKey = "pubky" + String(repeating: "y", count: 52)
                manager.authState = .authenticated

                do {
                    try await Task { try await manager.deleteProfile() }.value
                    XCTFail("Expected the deletion to fail")
                } catch {}

                XCTAssertEqual(steps.withLock { $0 }, isCancelled ? ["lists back", "lists again"] : ["lists back", "profile", "lists again"])
                XCTAssertEqual(starts, 1, "The wallet may have been closed meanwhile")
                XCTAssertEqual(publishing, isCancelled ? [] : [false], "A failed delete may have already removed the profile")
            }
        }
    }

    @MainActor
    func testADeletionStopsWhereItWasTakenOverOrCancelledWhileTheListsWentOut() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        for isCancelled in [false, true] {
            PaykitWalletPause.shared.set(false)
            try await withEmptyIdentityStorage {
                let manager = PubkyProfileManager(
                    profileDeleter: { _ in XCTFail("The profile's files stay") },
                    requireDeletable: { _ in },
                    takeBackLists: {
                        if isCancelled {
                            withUnsafeCurrentTask { $0?.cancel() }
                        } else {
                            PaykitWalletPause.shared.set(true)
                        }
                    },
                    giveListsAgain: {}
                )
                manager.publicKey = "pubky" + String(repeating: "y", count: 52)
                manager.authState = .authenticated

                do {
                    try await Task { try await manager.deleteProfile() }.value
                    XCTFail("Expected the deletion to fail")
                } catch {
                    if isCancelled {
                        XCTAssertTrue(error is CancellationError, "\(error)")
                    } else {
                        XCTAssertEqual(error as? PaykitRequestsError, .walletPaused)
                    }
                }
            }
        }
    }

    @MainActor
    func testADeletionCancelledBeforeTheListsAreTakenBackGivesThemAgain() async throws {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer { PubkyProfileManager.startPaykitWallet = savedStart }
        PubkyProfileManager.startPaykitWallet = {}
        try await withEmptyIdentityStorage {
            let steps = OSAllocatedUnfairLock(initialState: [String]())
            let manager = PubkyProfileManager(
                profileDeleter: { _ in XCTFail("The profile's files stay") },
                requireDeletable: { _ in withUnsafeCurrentTask { $0?.cancel() } },
                takeBackLists: { steps.withLock { $0.append("lists back") } },
                giveListsAgain: { steps.withLock { $0.append("lists again") } }
            )
            manager.publicKey = "pubky" + String(repeating: "y", count: 52)
            manager.authState = .authenticated

            do {
                try await Task { try await manager.deleteProfile() }.value
                XCTFail("Expected the deletion to fail")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }

            XCTAssertEqual(steps.withLock { $0 }, ["lists again"])
        }
    }

    @MainActor
    func testADeletionEndsSubscriptionsOnlyWhereTheUserWasToldAndBeforeTheProfileGoes() async throws {
        try await withEmptyIdentityStorage {
            for endsSubscriptions in [true, false] {
                let steps = OSAllocatedUnfairLock(initialState: [String]())
                let manager = PubkyProfileManager(
                    profileDeleter: { _ in steps.withLock { $0.append("profile") } },
                    requireDeletable: { endsSubscriptions in steps.withLock { $0.append("ends: \(endsSubscriptions)") } }
                )
                manager.publicKey = "pubky" + String(repeating: "y", count: 52)
                manager.authState = .authenticated

                try await manager.deleteProfile(endsSubscriptions: endsSubscriptions) { steps.withLock { $0.append("contacts") } }

                XCTAssertEqual(steps.withLock { $0 }, ["ends: \(endsSubscriptions)", "profile", "contacts"])
            }
        }
    }

    @MainActor
    func testADeletionWaitsForTheWalletToTellOfARunningSubscription() async throws {
        let savedOpen = PubkyProfileManager.openPaykitWallet
        defer { PubkyProfileManager.openPaykitWallet = savedOpen }
        try await withEmptyIdentityStorage {
            let isWalletOpen = OSAllocatedUnfairLock(initialState: false)
            PubkyProfileManager.openPaykitWallet = {
                XCTAssertFalse(PubkyProfileManager.isProfileDeletionInFlight, "No wallet opens during a deletion")
                await Task.yield()
                isWalletOpen.withLock { $0 = true }
            }
            let manager = PubkyProfileManager(
                profileDeleter: { _ in XCTFail("A refused deletion must not reach profile storage") },
                requireDeletable: { _ in
                    if isWalletOpen.withLock({ $0 }) {
                        throw PaykitContactsError.activeSubscription(endsAt: nil)
                    }
                }
            )
            manager.publicKey = "pubky" + String(repeating: "y", count: 52)
            manager.authState = .authenticated
            let session = try XCTUnwrap(manager.currentSession)

            do {
                try await manager.performProfileDeletion { try await manager.deleteProfile(expectedSession: session) }
                XCTFail("Expected the deletion to be refused")
            } catch {
                XCTAssertEqual(error as? PaykitContactsError, .activeSubscription(endsAt: nil))
            }

            XCTAssertEqual(manager.currentSession, session)
        }
    }

    @MainActor
    func testADeletionStopsWhileTheWalletCantTellOfSubscriptions() async throws {
        let savedOpen = PubkyProfileManager.openPaykitWallet
        defer { PubkyProfileManager.openPaykitWallet = savedOpen }
        try await withEmptyIdentityStorage {
            PubkyProfileManager.openPaykitWallet = { throw URLError(.notConnectedToInternet) }
            let manager = PubkyProfileManager()
            manager.publicKey = "pubky" + String(repeating: "y", count: 52)
            manager.authState = .authenticated
            let session = try XCTUnwrap(manager.currentSession)

            do {
                try await manager.performProfileDeletion { XCTFail("Nothing of the profile goes") }
                XCTFail("Expected the deletion to be refused")
            } catch {
                XCTAssertTrue(error is URLError, "\(error)")
            }

            XCTAssertEqual(manager.currentSession, session)
            XCTAssertFalse(manager.isDeletingProfile)
        }
    }

    /// A phone with a pubky made in Bitkit, whose wallet is asked before the profile goes.
    private final class AskedPhone: PaykitEnrollmentStateStore, @unchecked Sendable {
        let pubky = "pubky" + String(repeating: "y", count: 52)
        var marker: PaykitEnrollmentState?
        var isSwitchOn = true
        var isOpen = false
        var startFailure: Error?
        var deletions = 0

        func load() -> PaykitEnrollmentState? {
            marker
        }

        func save(_ state: PaykitEnrollmentState) {
            marker = state
        }

        private func hasWallet() async throws -> Bool {
            try await PaykitWalletService.mayHaveWallet(
                isAvailable: true, isSwitchOn: isSwitchOn, ringPubky: nil, signedIn: { (pubky, true) }, hasBackup: { _ in false },
                store: self
            )
        }

        /// What refuses the deletion of the profile. Nothing of it goes then.
        @MainActor
        func refusal() async throws -> Error? {
            let savedOpen = PubkyProfileManager.openPaykitWallet
            defer { PubkyProfileManager.openPaykitWallet = savedOpen }
            PubkyProfileManager.openPaykitWallet = { [self] in
                try await PaykitWalletService.openBeforeProfileDeletion(hasWallet: hasWallet, start: { self.startFailure })
            }
            let manager = PubkyProfileManager(
                profileDeleter: { [self] _ in deletions += 1 },
                requireDeletable: { [self] _ in
                    _ = try await PaykitWalletService.subscriptionsBeforeProfileDeletion(
                        isOpen: { self.isOpen }, hasWallet: hasWallet, isOfRing: { false },
                        readNow: { _, _ in throw WalletError.NeedsUser(failure: PaykitFakeFailure(code: "app_removed")) }, wakeFeed: {}
                    )
                }
            )
            manager.publicKey = pubky
            manager.authState = .authenticated
            let session = try XCTUnwrap(manager.currentSession)
            let deleted = deletions
            var isContactsTurn = false
            do {
                try await manager.performProfileDeletion {
                    try await manager.deleteProfile(expectedSession: session) { isContactsTurn = true }
                }
                XCTAssertTrue(isContactsTurn)
                return nil
            } catch {
                XCTAssertEqual(deletions, deleted, "The profile stays")
                XCTAssertFalse(isContactsTurn, "The contacts stay")
                XCTAssertEqual(manager.currentSession, session)
                XCTAssertFalse(manager.isDeletingProfile)
                return error
            }
        }
    }

    /// A pubky made in Bitkit gets a new app at once, but not while that can't be enrolled, as without a connection.
    @MainActor
    func testAProfileWhoseAppWasRemovedStaysUntilTheNextOneOpens() async throws {
        try await withEmptyIdentityStorage {
            let (phone, appId) = (AskedPhone(), Data([4]))
            phone.marker = PaykitEnrollmentState(
                reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: appId, identity: phone.pubky, scopes: "s"
            )
            phone.isOpen = true

            let first = try await phone.refusal()
            XCTAssertEqual(first.map(PaykitWalletService.isRemoved), true)
            // The feed ends with that read, and the wallet closes.
            XCTAssertTrue(try phone.enrollAnew(insteadOf: appId))
            phone.isOpen = false
            for failure in [WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")), .NotSigner] {
                phone.startFailure = failure
                let retry = try await phone.refusal()
                XCTAssertNotNil(retry, "\(failure)")
            }

            XCTAssertEqual(phone.deletions, 0)
        }
    }

    /// As one restored from the recovery phrase whose wallet didn't open yet: the phone it comes from may use the profile.
    @MainActor
    func testAProfileStaysUntilThisPhonesFirstWalletOpens() async throws {
        try await withEmptyIdentityStorage {
            let phone = AskedPhone()
            let failures: [Error?] = [WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")), URLError(.timedOut), nil]
            for failure in failures {
                phone.startFailure = failure
                let refusal = try await phone.refusal()
                XCTAssertNotNil(refusal, "\(String(describing: failure))")
            }
            XCTAssertEqual(phone.deletions, 0)

            // None ever opens here while another installation signs.
            phone.startFailure = WalletError.NotSigner
            let refusal = try await phone.refusal()
            XCTAssertNil(refusal)
            XCTAssertEqual(phone.deletions, 1)
        }
    }

    /// Nothing opens the wallet then, so nobody can tell which subscriptions of an app that was set up here run.
    @MainActor
    func testWithPaykitSwitchedOffOnlyAProfileWithoutAnAppHereGoes() async throws {
        try await withEmptyIdentityStorage {
            let phone = AskedPhone()
            phone.isSwitchOn = false
            func marker(appId: Data? = nil, removed: Data? = nil) -> PaykitEnrollmentState {
                PaykitEnrollmentState(
                    reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: appId, identity: phone.pubky, scopes: "s",
                    removedAppId: removed
                )
            }

            for state in [marker(appId: Data([4])), marker(removed: Data([4]))] {
                phone.marker = state
                let refusal = try await phone.refusal()
                XCTAssertEqual(refusal as? PaykitRequestsError, .walletUnavailable)
            }
            XCTAssertEqual(phone.deletions, 0)

            phone.marker = nil
            let refusal = try await phone.refusal()
            XCTAssertNil(refusal)
            XCTAssertEqual(phone.deletions, 1)
        }
    }

    @MainActor
    func testAPhoneAnotherOneTookOverFromDeletesNothing() async throws {
        let savedOpen = PubkyProfileManager.openPaykitWallet
        defer {
            PubkyProfileManager.openPaykitWallet = savedOpen
            PaykitWalletPause.shared.set(false)
        }
        try await withEmptyIdentityStorage {
            for isKnown in [true, false] {
                PaykitWalletPause.shared.set(isKnown)
                var openings = 0
                PubkyProfileManager.openPaykitWallet = { openings += 1 }
                let manager = PubkyProfileManager(
                    profileDeleter: { _ in
                        XCTFail("The other phone goes on with the profile")
                        throw CancellationError()
                    },
                    requireDeletable: { _ in
                        XCTAssertFalse(isKnown, "Nothing is asked for")
                        // The feed finds it out meanwhile.
                        PaykitWalletPause.shared.set(true)
                    }
                )
                manager.publicKey = "pubky" + String(repeating: "y", count: 52)
                manager.authState = .authenticated
                let session = try XCTUnwrap(manager.currentSession)

                // A retry is refused as the first try was.
                for _ in 0 ..< 2 {
                    do {
                        try await manager.performProfileDeletion {
                            try await manager.deleteProfile(expectedSession: session) { XCTFail("The contacts stay") }
                        }
                        XCTFail("Expected the deletion to be refused")
                    } catch {
                        XCTAssertEqual(error as? PaykitRequestsError, .walletPaused)
                    }
                    XCTAssertEqual(openings, isKnown ? 0 : 1, "Once it is known, nothing is asked for")
                    XCTAssertEqual(manager.currentSession, session)
                    XCTAssertFalse(manager.isDeletingProfile)
                }
            }
        }
    }

    @MainActor
    func testARefusedAdoptionLeavesTheSessionOfTheSignedInPubkyAlone() async throws {
        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            manager.publicKey = "pubky" + String(repeating: "y", count: 52)
            manager.authState = .authenticated
            let session = try XCTUnwrap(manager.currentSession)

            do {
                _ = try await manager.adoptRingIdentity(pubky: String(repeating: "o", count: 52), loadSecret: { _, _ in
                    XCTFail("Another pubky is signed in")
                    return nil
                })
                XCTFail("Expected adoption to be refused")
            } catch PubkyServiceError.identityChanged {}

            XCTAssertEqual(manager.currentSession, session)
        }
    }

    /// The epoch comes before the key, so a sign-out since the key was read ends the sign-in too.
    @MainActor
    func testAdoptionIsRefusedDuringASignOutBeforeItReadsTheKey() async throws {
        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            await PubkySessionService.shared.beginProfileTeardown()
            let adoption = await Task {
                try await manager.adoptRingIdentity(
                    pubky: ringKeyA,
                    loadSecret: { _, _ in
                        XCTFail("The sign-out comes first")
                        return nil
                    },
                    signIn: { _ in }
                )
            }.result
            await PubkySessionService.shared.endProfileTeardown()

            XCTAssertThrowsError(try adoption.get()) { error in
                guard case PubkyServiceError.identityChanged = error else { return XCTFail("\(error)") }
            }
            XCTAssertNil(AdoptedPubkyReference.current)
        }
    }

    @MainActor
    func testAutomaticPaykitSessionAppearsWhenTheSessionChangeEndsAndIsAnnounced() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let manager = PubkyProfileManager()
            manager.publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            manager.authState = .authenticated
            var sessionsWhenSettled: [PubkyProfileManager.SignedInSession?] = []
            let subscription = PubkyProfileManager.sessionSettledPublisher.sink { sessionsWhenSettled.append(manager.automaticPaykitSession) }
            defer { subscription.cancel() }
            var sessionDuringChange: PubkyProfileManager.SignedInSession?

            _ = try? await manager.adoptRingIdentity(pubky: XCTUnwrap(manager.publicKey), loadSecret: { _, _ in
                sessionDuringChange = manager.automaticPaykitSession
                return nil
            })

            XCTAssertNil(sessionDuringChange, "No automatic session while a session change is in flight, though authState reads authenticated")
            XCTAssertEqual(sessionsWhenSettled.count, 1)
            XCTAssertNotNil(sessionsWhenSettled.first ?? nil, "The session is readable when the change is announced as settled")
        }
    }

    @MainActor
    func testTheContactsGoOnlyOnceTheProfileIsDeleted() async throws {
        try await withEmptyIdentityStorage {
            for fails in [true, false] {
                let steps = DeletionSteps()
                let manager = PubkyProfileManager(profileDeleter: { _ in
                    if fails {
                        throw URLError(.notConnectedToInternet)
                    }
                    await MainActor.run { steps.all.append("profile") }
                })
                manager.publicKey = "pubky" + String(repeating: "y", count: 52)
                manager.authState = .authenticated

                do {
                    try await manager.deleteProfile { steps.all.append("contacts") }
                    XCTAssertFalse(fails, "A failed profile delete throws")
                } catch {
                    XCTAssertTrue(fails, "A deleted profile signs out without an error: \(error)")
                }

                XCTAssertEqual(steps.all, fails ? [] : ["profile", "contacts"], "A failed profile delete keeps the contacts")
            }
        }
    }

    @MainActor
    func testAProfileReadFromBeforeAFailedCopyDeletionCannotRestorePublicEndpoints() async throws {
        try await withEmptyIdentityStorage {
            UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
            UserDefaults.standard.set(false, forKey: "pubky_profile_deletion")
            var profile = makeProfile(publicKey: ringKeyA, name: "Alice")
            profile.revision = "revision"
            let stub = RemoteProfileStub(profiles: [ringKeyA: profile], holdsRequests: true)
            let manager = PubkyProfileManager(
                remoteProfileResolver: { try await stub.resolve($0) },
                profileDeleter: { _ in
                    // The pubky.app profile went, but removing Bitkit's copy failed.
                    throw URLError(.networkConnectionLost)
                }
            )
            manager.publicKey = ringKeyA
            manager.authState = .authenticated
            let load = Task { await manager.loadProfile() }
            await stub.waitForRequests(1)

            await XCTAssertThrowsErrorAsync { try await manager.deleteProfile() }
            XCTAssertFalse(PaykitPublicEndpoints.isPublishing(isEnabled: true))
            await stub.release(request: 0)
            await load.value
            XCTAssertFalse(PaykitPublicEndpoints.isPublishing(isEnabled: true))
            XCTAssertNotNil(manager.currentSession)

            await stub.setHoldsRequests(false)
            await manager.loadProfile()
            XCTAssertTrue(PaykitPublicEndpoints.isPublishing(isEnabled: true), "A fresh read confirmed a live profile")
        }
    }

    @MainActor
    func testTagsCannotEditASurvivingCopyWhileDeletionIsOpen() async throws {
        try await withEmptyIdentityStorage {
            UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
            UserDefaults.standard.set(false, forKey: "pubky_profile_deletion")
            var survivingCopy = makeProfile(publicKey: ringKeyA, name: "Alice")
            survivingCopy.revision = nil
            let stub = RemoteProfileStub(profiles: [ringKeyA: survivingCopy])
            let publishCount = OSAllocatedUnfairLock(initialState: 0)
            let deleteFails = OSAllocatedUnfairLock(initialState: true)
            let manager = PubkyProfileManager(
                remoteProfileResolver: { try await stub.resolve($0) },
                profilePublisher: { _, _ in publishCount.withLock { $0 += 1 } },
                profileDeleter: { _ in
                    if deleteFails.withLock({ $0 }) {
                        throw URLError(.networkConnectionLost)
                    }
                }
            )
            manager.publicKey = ringKeyA
            manager.authState = .authenticated

            await XCTAssertThrowsErrorAsync { try await manager.deleteProfile() }
            await manager.loadProfile()

            XCTAssertTrue(manager.isProfileDeletionOpen)
            XCTAssertNil(manager.profile?.revision)
            XCTAssertFalse(PaykitPublicEndpoints.isPublishing(isEnabled: true))
            XCTAssertFalse(ProfileView.canEditTags(canEditProfile: true, profile: manager.profile, isDeletionOpen: manager.isProfileDeletionOpen))
            XCTAssertTrue(ProfileView.canEditTags(canEditProfile: true, profile: manager.profile, isDeletionOpen: false))

            // A tag save from an already-open editor cannot recreate the profile while deletion is open.
            let tagSaved = try await manager.saveProfileForTesting(
                name: "Alice",
                bio: "",
                links: [],
                tags: ["friend"],
                keepsDeletion: true
            )
            XCTAssertFalse(tagSaved)
            XCTAssertEqual(publishCount.withLock { $0 }, 0)
            XCTAssertTrue(manager.isProfileDeletionOpen)
            XCTAssertFalse(PaykitPublicEndpoints.isPublishing(isEnabled: true))

            // Explicit Save from Edit Profile recreates the profile, clears the open deletion, and re-enables tags.
            let recreated = try await manager.saveProfileForTesting(name: "Alice", bio: "", links: [], tags: ["friend"])

            XCTAssertTrue(recreated)
            XCTAssertEqual(publishCount.withLock { $0 }, 1)
            XCTAssertFalse(manager.isProfileDeletionOpen)
            XCTAssertTrue(PaykitPublicEndpoints.isPublishing(isEnabled: true))
            XCTAssertTrue(ProfileView.canEditTags(canEditProfile: true, profile: manager.profile, isDeletionOpen: manager.isProfileDeletionOpen))

            // Retrying Delete Profile after an interrupted deletion remains accessible and completes when the fault clears.
            let endSession = PubkyProfileManager.endSignedInSession
            defer { PubkyProfileManager.endSignedInSession = endSession }
            await XCTAssertThrowsErrorAsync { try await manager.deleteProfile() }
            await manager.loadProfile()
            XCTAssertTrue(manager.isProfileDeletionOpen)
            deleteFails.withLock { $0 = false }
            PubkyProfileManager.endSignedInSession = { _ in }
            try await manager.deleteProfile()
            XCTAssertNil(manager.publicKey)
            XCTAssertFalse(manager.isProfileDeletionOpen)
        }
    }

    /// The mark of an earlier version doesn't name its pubky, and holds until a live profile is found all the same.
    @MainActor
    func testAnOpenDeletionIsNotedForItsPubky() async throws {
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer { PubkyProfileManager.publishPublicEndpoints = publish }
        for hasOlderMark in [false, true] {
            let message = "Older mark: \(hasOlderMark)"
            try await withEmptyIdentityStorage {
                UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
                UserDefaults.standard.set(hasOlderMark, forKey: "pubky_profile_deletion")
                let events = TeardownEvents()
                PubkyProfileManager.publishPublicEndpoints = { events.record("sync") }
                var profile = makeProfile(publicKey: ringKeyA, name: "Alice")
                profile.revision = "revision"
                let stub = RemoteProfileStub(profiles: [bareRingKeyA: profile])
                let manager = PubkyProfileManager(
                    remoteProfileResolver: { try await stub.resolve($0) },
                    profileDeleter: { _ in throw URLError(.networkConnectionLost) }
                )
                manager.publicKey = bareRingKeyA
                manager.authState = .authenticated
                XCTAssertEqual(manager.isProfileDeletionOpen, hasOlderMark, message)
                XCTAssertEqual(PaykitPublicEndpoints.isPublishing(isEnabled: true), !hasOlderMark, message)

                await XCTAssertThrowsErrorAsync { try await manager.deleteProfile() }
                XCTAssertEqual(UserDefaults.standard.object(forKey: "pubky_profile_deletion") as? String, ringKeyA, message)
                XCTAssertEqual(events.take(), hasOlderMark ? [] : ["sync"], "They went with the older mark already, \(message)")
                XCTAssertTrue(manager.isProfileDeletionOpen, message)
                XCTAssertTrue(PubkyProfileManager.isDeletionNoted(for: ringKeyA), message)
                XCTAssertFalse(PubkyProfileManager.isDeletionNoted(for: ringKeyB), message)
                XCTAssertFalse(PaykitPublicEndpoints.isPublishing(isEnabled: true), message)

                await manager.loadProfile()
                XCTAssertFalse(manager.isProfileDeletionOpen, message)
                XCTAssertTrue(PaykitPublicEndpoints.isPublishing(isEnabled: true), message)
            }
        }
    }

    /// They are withdrawn from before the profile goes. A pubky linked from Pubky Ring keeps its profile, and shares them until it leaves.
    @MainActor
    func testADeletedProfilesEndpointsStayDownUntilItHasOneAgain() async throws {
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer { PubkyProfileManager.publishPublicEndpoints = publish }
        let isPublishing = { PaykitPublicEndpoints.isPublishing(isEnabled: true) }
        for isRings in [false, true] {
            let message = "Pubky Ring's: \(isRings)"
            try await withEmptyIdentityStorage {
                UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
                UserDefaults.standard.set(false, forKey: "pubky_profile_deletion")
                if isRings {
                    AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, ringKeyA)
                }
                let events = TeardownEvents()
                PubkyProfileManager.publishPublicEndpoints = { events.record("sync, publishing: \(isPublishing())") }
                PubkyProfileManager.endSignedInSession = { _ in throw PubkyServiceError.authFailed("revoke failed") }
                var profile = makeProfile(publicKey: ringKeyA, name: "Alice")
                profile.revision = "revision"
                let stub = RemoteProfileStub(profiles: [ringKeyA: profile], holdsRequests: true)
                let fails = OSAllocatedUnfairLock(initialState: false)
                let delete: PubkyProfileManager.ProfileDeleter = { _ in
                    if fails.withLock({ $0 }) {
                        throw URLError(.notConnectedToInternet)
                    }
                    events.record("profile, publishing: \(PaykitPublicEndpoints.isPublishing(isEnabled: true))")
                }
                let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) }, profileDeleter: delete)
                manager.publicKey = ringKeyA
                manager.authState = .authenticated
                let load = Task { await manager.loadProfile() }
                await stub.waitForRequests(1)

                await XCTAssertThrowsErrorAsync {
                    try await manager.deleteProfile {
                        // It read the profile before that was deleted.
                        await stub.release(request: 0)
                        await load.value
                        XCTAssertEqual(isPublishing(), isRings, "While the contacts go, \(message)")
                    }
                }
                XCTAssertEqual(
                    events.take(), isRings ? ["profile, publishing: true"] : ["sync, publishing: false", "profile, publishing: false"], message
                )
                XCTAssertFalse(manager.isProfileSetupPending, "Create Profile would open, \(message)")

                fails.withLock { $0 = true }
                await XCTAssertThrowsErrorAsync { try await manager.deleteProfile() }
                XCTAssertEqual(isPublishing(), isRings, "Another try brings nothing back, \(message)")

                await stub.setHoldsRequests(false)
                let restarted = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) }, profileDeleter: delete)
                XCTAssertFalse(restarted.isProfileSetupPending, "Its profile is looked for first, \(message)")
                XCTAssertEqual(isPublishing(), isRings, "Until that is found, \(message)")
                restarted.publicKey = ringKeyA
                restarted.authState = .authenticated
                await restarted.loadProfile()
                XCTAssertTrue(isPublishing(), "It has a profile again, \(message)")

                fails.withLock { $0 = false }
                PubkyProfileManager.endSignedInSession = { _ in }
                try await restarted.deleteProfile()
                XCTAssertNil(restarted.publicKey, message)
                XCTAssertTrue(isPublishing(), "Nothing is left for the next pubky, \(message)")
            }
        }
    }

    /// Its answer can come while the profile or the contacts go, or once the deletion has ended with the pubky still signed in.
    @MainActor
    func testASaveFromBeforeTheDeletionLeavesTheEndpointsDown() async throws {
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer { PubkyProfileManager.publishPublicEndpoints = publish }
        PubkyProfileManager.publishPublicEndpoints = {}
        let isPublishing = { PaykitPublicEndpoints.isPublishing(isEnabled: true) }
        for answer in ["with the profile", "with the contacts", "afterwards"] {
            let message = "The save's answer comes \(answer)"
            try await withEmptyIdentityStorage {
                UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
                let publications = ProfilePublications()
                await publications.hold()
                let saving = OSAllocatedUnfairLock<Task<Bool, Error>?>(initialState: nil)
                let answerSave: @Sendable () async -> Void = {
                    await publications.release()
                    _ = try? await saving.withLock { $0 }?.value
                }
                let manager = PubkyProfileManager(
                    profilePublisher: {
                        try await publications.publish($0, expectedIdentity: $1)
                        throw PubkyAppProfileError.tagsNotSaved(revision: "revision")
                    },
                    profileDeleter: { _ in
                        if answer == "with the profile" {
                            await answerSave()
                        }
                    }
                )
                manager.publicKey = ringKeyA
                manager.authState = .authenticated
                let save = Task { try await manager.saveProfileForTesting(name: "Alice", bio: "", links: [], tags: ["friend"]) }
                saving.withLock { $0 = save }
                await publications.waitUntilHeld(1)

                let deletion = Task {
                    try await manager.deleteProfile {
                        if answer == "with the contacts" {
                            await answerSave()
                        }
                        XCTAssertFalse(isPublishing(), message)
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
                await XCTAssertThrowsErrorAsync { try await deletion.value }
                await answerSave()
                XCTAssertNotNil(manager.currentSession, message)
                XCTAssertFalse(isPublishing(), message)

                _ = try? await manager.saveProfileForTesting(name: "Alice", bio: "", links: [], tags: ["friend"])
                XCTAssertTrue(isPublishing(), "Saved since, \(message)")
            }
        }
    }

    @MainActor
    func testAFailedDeletionShowsWhatItLeftWithoutPublishingOrOpeningSetup() async throws {
        enum Left: CaseIterable { case profile, copy, nothing }
        for left in Left.allCases {
            try await withEmptyIdentityStorage {
                UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
                var before = makeProfile(publicKey: ringKeyA, name: "Alice")
                before.revision = "before"
                var after = before
                after.revision = left == .profile ? "after" : nil
                let stub = RemoteProfileStub(profiles: left == .nothing ? [:] : [ringKeyA: after])
                let manager = PubkyProfileManager(
                    remoteProfileResolver: { try await stub.resolve($0) },
                    profileDeleter: { _ in throw URLError(.networkConnectionLost) }
                )
                manager.publicKey = ringKeyA
                manager.authState = .authenticated
                manager.profile = before
                await XCTAssertThrowsErrorAsync { try await manager.deleteProfile() }

                let reloaded = try await manager.reloadAfterFailedDeletion()

                let expected: PubkyProfileManager.ProfileLeft = switch left {
                case .profile: .published(revision: "after")
                case .copy: .copy
                case .nothing: .nothing
                }
                XCTAssertEqual(reloaded, expected)
                XCTAssertEqual(manager.profile?.name, "Alice", "\(left)")
                XCTAssertEqual(manager.profile?.revision, after.revision, "\(left)")
                XCTAssertEqual(
                    ProfileView.canEditTags(canEditProfile: true, profile: manager.profile, isDeletionOpen: manager.isProfileDeletionOpen),
                    left == .profile, "\(left)"
                )
                XCTAssertTrue(manager.isProfileDeletionOpen, "\(left)")
                XCTAssertFalse(PaykitPublicEndpoints.isPublishing(isEnabled: true), "\(left)")
                XCTAssertFalse(manager.isProfileSetupPending, "\(left)")
            }
        }
    }

    /// Edit Profile, opened on `opened` and changed by `edit`, once the deletion of that profile failed.
    @MainActor
    private func formAfterFailedDeletion(
        of opened: PubkyProfile,
        leaving stub: RemoteProfileStub,
        publications: ProfilePublications = ProfilePublications(),
        edit: @MainActor (EditProfileForm) -> Void = { _ in }
    ) async -> (manager: PubkyProfileManager, form: EditProfileForm) {
        UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
        let manager = PubkyProfileManager(
            remoteProfileResolver: { try await stub.resolve($0) },
            profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
            savedProfile: { _ in nil },
            profileDeleter: { _ in throw URLError(.networkConnectionLost) }
        )
        manager.publicKey = ringKeyA
        manager.authState = .authenticated
        manager.profile = opened
        let form = EditProfileForm()
        form.open(from: manager)
        XCTAssertFalse(form.isReloadOwed)
        edit(form)
        await XCTAssertThrowsErrorAsync { try await manager.deleteProfile() }
        return (manager, form)
    }

    private func makeProfile(name: String, imageUrl: String? = nil, tags: [String] = [], revision: String?) -> PubkyProfile {
        var profile = makeProfile(publicKey: ringKeyA, name: name).withImageUrl(imageUrl).withTags(tags)
        profile.revision = revision
        return profile
    }

    @MainActor
    func testAFormKeepsItsEditsWhileTheReloadAfterAFailedDeletionFails() async throws {
        try await withEmptyIdentityStorage {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(name: "Alice", revision: nil)])
            await stub.makeUnreachable(ringKeyA)
            let (manager, form) = await formAfterFailedDeletion(of: makeProfile(name: "Alice", revision: "before"), leaving: stub) {
                $0.username = "Alicia"
                $0.avatarImage = UIImage()
            }

            await XCTAssertThrowsErrorAsync { try await form.reloadAfterFailedDeletion(from: manager) }
            XCTAssertTrue(form.isReloadOwed)
            await form.reloadAfterRefusedSave(from: manager)
            XCTAssertEqual(form.username, "Alicia")
            XCTAssertNotNil(form.avatarImage)
            XCTAssertEqual(form.baseRevision, "before")
            XCTAssertTrue(form.isReloadOwed, "The next save looks again")

            await stub.makeReachable(ringKeyA)
            try await form.reloadAfterFailedDeletion(from: manager)
            XCTAssertEqual(form.username, "Alicia")
            XCTAssertNil(form.baseRevision)
            XCTAssertFalse(form.isReloadOwed)
        }
    }

    /// Another device renamed the profile, took out "old" and added "theirs" before the deletion.
    @MainActor
    func testAFormTakesWhatTheCopyAFailedDeletionLeftHasAndKeepsItsEdits() async throws {
        try await withEmptyIdentityStorage {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(name: "Bob", tags: ["gone", "theirs"], revision: nil)])
            let opened = makeProfile(name: "Alice", tags: ["old", "gone"], revision: "before")
            let (manager, form) = await formAfterFailedDeletion(of: opened, leaving: stub) {
                $0.bio = "Typed"
                $0.tags = ["old", "mine"]
            }

            try await form.reloadAfterFailedDeletion(from: manager)

            XCTAssertEqual(form.username, "Bob")
            XCTAssertEqual(form.bio, "Typed")
            XCTAssertEqual(form.tags, ["theirs", "mine"])
            XCTAssertEqual(form.baseTags, ["gone", "theirs"])
            XCTAssertNil(form.baseRevision)
        }
    }

    @MainActor
    func testAPictureAFailedDeletionRemovedIsNotSavedAgain() async throws {
        try await withEmptyIdentityStorage {
            let publications = ProfilePublications()
            let opened = makeProfile(name: "Alice", imageUrl: "pubky://\(ringKeyA)/pub/paykit/files/avatar.jpg", revision: "before")
            let (manager, form) = await formAfterFailedDeletion(of: opened, leaving: RemoteProfileStub(), publications: publications)

            try await form.reloadAfterFailedDeletion(from: manager)
            XCTAssertEqual(form.username, "Alice")
            XCTAssertNil(form.baseRevision)
            XCTAssertEqual(form.baseTags, [], "All of its tags are created again")
            XCTAssertNil(manager.displayImageUri)

            let isSaved = try await manager.saveProfileForTesting(name: form.username, bio: form.bio, links: [], tags: form.tags)
            XCTAssertTrue(isSaved)
            let published = await publications.published
            XCTAssertEqual(published.map(\.name), ["Alice"])
            XCTAssertEqual(published.map(\.image), [nil])
        }
    }

    /// The profile changed in pubky.app before its deletion failed.
    @MainActor
    func testARefusedSaveAfterAFailedDeletionKeepsTheEditsAndPublishesNoEndpoints() async throws {
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer { PubkyProfileManager.publishPublicEndpoints = publish }
        PubkyProfileManager.publishPublicEndpoints = {}
        let isPublishing = { PaykitPublicEndpoints.isPublishing(isEnabled: true) }
        try await withEmptyIdentityStorage {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(name: "Bob", tags: ["old"], revision: "after")])
            let opened = makeProfile(name: "Alice", tags: ["old"], revision: "before")
            let (manager, form) = await formAfterFailedDeletion(of: opened, leaving: stub) { $0.tags = ["old", "mine"] }

            try await form.reloadAfterFailedDeletion(from: manager)
            XCTAssertEqual(form.username, "Alice")
            XCTAssertEqual(form.baseRevision, "before", "The next save tells the user of the change")

            await form.reloadAfterRefusedSave(from: manager)
            XCTAssertEqual(form.username, "Bob")
            XCTAssertEqual(form.tags, ["old", "mine"])
            XCTAssertEqual(form.baseRevision, "after")
            XCTAssertTrue(manager.isProfileDeletionOpen)
            XCTAssertFalse(isPublishing(), "Nothing was saved")

            let isSaved = try await manager.saveProfileForTesting(name: form.username, bio: form.bio, links: [], tags: form.tags)
            XCTAssertTrue(isSaved)
            XCTAssertTrue(isPublishing())
        }
    }

    @MainActor
    func testAFailedDeletionReloadsAFormTheUserDidNotChange() async throws {
        for hasPickedPhoto in [false, true] {
            try await withEmptyIdentityStorage {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(name: "Bob", tags: ["theirs"], revision: "after")])
                let opened = makeProfile(name: "Alice", tags: ["old"], revision: "before")
                let (manager, form) = await formAfterFailedDeletion(of: opened, leaving: stub) {
                    $0.avatarImage = hasPickedPhoto ? UIImage() : nil
                }

                try await form.reloadAfterFailedDeletion(from: manager)

                XCTAssertEqual(form.username, hasPickedPhoto ? "Alice" : "Bob")
                XCTAssertEqual(form.tags, hasPickedPhoto ? ["old"] : ["theirs"])
                XCTAssertEqual(form.baseRevision, hasPickedPhoto ? "before" : "after")
            }
        }
    }

    /// The user leaves the form, or doesn't, while its save looks at what is left.
    @MainActor
    func testASaveThatStillLooksAtWhatIsLeftEndsWhenTheUserLeaves() async throws {
        for (isLeft, isFound) in [(true, true), (true, false), (false, true)] {
            let message = "Left: \(isLeft), found: \(isFound)"
            try await withEmptyIdentityStorage {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(name: "Alice", revision: nil)], holdsRequests: true)
                if !isFound {
                    await stub.makeUnreachable(ringKeyA)
                }
                let opened = makeProfile(name: "Alice", revision: "before")
                let (manager, _) = await formAfterFailedDeletion(of: opened, leaving: stub)
                let form = EditProfileForm()
                form.open(from: manager)
                let look = Task { try await form.maySave(to: manager) }
                await stub.waitForRequests(1)
                form.isShown = !isLeft
                await stub.release(request: 0)
                let maySave = try await look.value
                XCTAssertEqual(maySave, !isLeft, message)
            }
        }
    }

    @MainActor
    func testAFormThatAppearsAgainKeepsItsEdits() {
        let manager = PubkyProfileManager()
        manager.profile = makeProfile(name: "Alice", revision: "before")
        let form = EditProfileForm()
        form.open(from: manager)
        form.username = "Alicia"

        form.open(from: manager)

        XCTAssertEqual(form.username, "Alicia")
    }

    /// Another screen covers the form before its save ends, and the user comes back to it.
    @MainActor
    func testAFormSavedWhileItIsNotShownLoadsTheSavedProfileAgain() {
        let manager = PubkyProfileManager()
        manager.profile = makeProfile(name: "Alice", revision: "before")
        let form = EditProfileForm()
        form.open(from: manager)
        form.username = "Alicia "
        form.avatarImage = UIImage()
        form.isShown = false
        manager.profile = makeProfile(name: "Alicia", revision: "saved")
        XCTAssertFalse(form.endSave())

        form.isShown = true
        form.open(from: manager)

        XCTAssertEqual(form.username, "Alicia")
        XCTAssertEqual(form.baseRevision, "saved")
        XCTAssertNil(form.avatarImage)
        XCTAssertTrue(form.endSave())
    }

    /// The save stored the new name without the tags. Another device then changed it, and a deletion left the copy.
    @MainActor
    func testAFormGoesOnFromWhatAPartlyFailedSaveStored() async throws {
        try await withEmptyIdentityStorage {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(name: "Bob", revision: nil)])
            let opened = makeProfile(name: "Alice", revision: "before")
            let (manager, form) = await formAfterFailedDeletion(of: opened, leaving: stub) {
                $0.username = "Alicia "
                $0.tags = ["mine"]
                let sent = PubkyProfileData(name: $0.username, bio: $0.bio, image: nil, links: $0.linkData, tags: $0.tags)
                $0.bio = "Typed since"
                $0.goOn(from: self.makeProfile(name: "Alicia", revision: "stored"), sent: sent)
                XCTAssertEqual($0.username, "Alicia")
                XCTAssertEqual($0.bio, "Typed since")
            }

            try await form.reloadAfterFailedDeletion(from: manager)

            XCTAssertEqual(form.username, "Bob")
            XCTAssertEqual(form.bio, "Typed since")
            XCTAssertEqual(form.tags, ["mine"])
        }
    }

    @MainActor
    func testOnlyAFormReloadedOverItsEditsAsksToMakeThemAgain() async throws {
        try await withEmptyIdentityStorage {
            let opened = makeProfile(name: "Alice", revision: "before")
            let (manager, form) = await formAfterFailedDeletion(of: opened, leaving: RemoteProfileStub())
            let error = PubkyAppProfileError.changedElsewhere
            XCTAssertEqual(form.errorDescription(for: error), t("profile__edit_changed_error"))
            try await form.reloadAfterFailedDeletion(from: manager)
            XCTAssertEqual(form.errorDescription(for: error), t("other__try_again"))
        }
    }

    @MainActor
    func testAFormTakesTagsAddedElsewhereAtTheSameRevision() async throws {
        try await withEmptyIdentityStorage {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(name: "Alice", tags: ["old", "theirs"], revision: "before")])
            let opened = makeProfile(name: "Alice", tags: ["old"], revision: "before")
            let (manager, form) = await formAfterFailedDeletion(of: opened, leaving: stub) { $0.username = "Alicia" }

            try await form.reloadAfterFailedDeletion(from: manager)

            XCTAssertEqual(form.username, "Alicia")
            XCTAssertEqual(form.tags, ["old", "theirs"])
        }
    }

    @MainActor
    func testAnEditedLinkKeepsOneAddedElsewhere() async throws {
        try await withEmptyIdentityStorage {
            let link = PubkyProfileLink(label: "Site", url: "https://example.com")
            let theirs = PubkyProfileLink(label: "Shop", url: "https://shop.example.com")
            func profile(_ links: [PubkyProfileLink], revision: String?) -> PubkyProfile {
                var profile = PubkyProfile(publicKey: ringKeyA, name: "Alice", bio: "", imageUrl: nil, links: links, status: nil)
                profile.revision = revision
                return profile
            }
            let stub = RemoteProfileStub(profiles: [ringKeyA: profile([link, theirs], revision: nil)])
            let (manager, form) = await formAfterFailedDeletion(of: profile([link], revision: "before"), leaving: stub) {
                $0.links[0].url = "https://example.com/new"
            }

            try await form.reloadAfterFailedDeletion(from: manager)

            XCTAssertEqual(form.linkData.map(\.url), ["https://example.com/new", "https://shop.example.com"])
        }
    }

    @MainActor
    func testAFormOpenedAfterAFailedDeletionLooksWhatIsLeftBeforeItsSave() async throws {
        try await withEmptyIdentityStorage {
            let (manager, _) = await formAfterFailedDeletion(of: makeProfile(name: "Alice", revision: "before"), leaving: RemoteProfileStub())
            let form = EditProfileForm()
            form.open(from: manager)
            XCTAssertTrue(form.isReloadOwed)
        }
    }

    /// The deletion took the pubky.app profile and left Bitkit's copy, which a load found before the save's answer came.
    @MainActor
    func testASaveFromBeforeAFailedDeletionKeepsTheProfileReadSince() async throws {
        for missesTags in [false, true] {
            let message = "Its tags were not saved: \(missesTags)"
            try await withEmptyIdentityStorage {
                UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], holdsRequests: true)
                let publications = ProfilePublications()
                await publications.hold()
                var saved = makeProfile(publicKey: ringKeyA, name: "Alicia")
                saved.revision = "revision"
                let storedProfile = saved
                let isNextMissingTags = OSAllocatedUnfairLock(initialState: missesTags)
                let manager = PubkyProfileManager(
                    remoteProfileResolver: { try await stub.resolve($0) },
                    profilePublisher: {
                        try await publications.publish($0, expectedIdentity: $1)
                        let isMissingTags = isNextMissingTags.withLock { isNext in
                            defer { isNext = false }
                            return isNext
                        }
                        if isMissingTags {
                            throw PubkyAppProfileError.tagsNotSaved(revision: "revision")
                        }
                    },
                    savedProfile: { _ in storedProfile },
                    profileDeleter: { _ in throw URLError(.networkConnectionLost) }
                )
                manager.publicKey = ringKeyA
                manager.authState = .authenticated
                // The save drops this load, and would have it run again if it failed.
                let load = Task { await manager.loadProfile() }
                await stub.waitForRequests(1)
                let save = Task { try await manager.saveProfileForTesting(name: "Alicia", bio: "", links: [], tags: ["friend"]) }
                await publications.waitUntilHeld(1)
                await stub.release(request: 0)
                await load.value

                await XCTAssertThrowsErrorAsync { try await manager.deleteProfile() }
                await stub.setHoldsRequests(false)
                await manager.loadProfile()
                await stub.setHoldsRequests(true)
                await publications.release()
                do {
                    let isSaved = try await save.value
                    XCTAssertFalse(isSaved, message)
                    XCTAssertFalse(missesTags, "The tags are reported")
                } catch PubkyAppProfileError.tagsNotSavedBeforeDeletion {
                    XCTAssertTrue(missesTags)
                }

                XCTAssertFalse(manager.isLoadingProfile, message)
                await publications.hold()
                let failedSave = Task { try await manager.saveProfileForTesting(name: "Alicia", bio: "", links: [], tags: []) }
                await publications.waitUntilHeld(1)
                await publications.release(failing: true)
                await XCTAssertThrowsErrorAsync { try await failedSave.value }
                XCTAssertFalse(manager.isLoadingProfile, "A later failed save doesn't run the dropped load, \(message)")

                XCTAssertNil(manager.profile?.revision, message)
                XCTAssertEqual(manager.profile?.name, "Alice", message)
                XCTAssertEqual(manager.cachedName, "Alice", message)
                XCTAssertTrue(manager.isProfileDeletionOpen, message)

                // A save from now on brings the profile back.
                let isSavedAgain = try await manager.saveProfileForTesting(name: "Alicia", bio: "", links: [], tags: [])
                XCTAssertTrue(isSavedAgain, message)
                XCTAssertEqual(manager.profile?.revision, "revision", message)
                XCTAssertFalse(manager.isProfileDeletionOpen, message)
            }
        }
    }

    @MainActor
    func testDeletionSessionRejectsAReplacementAndANewSessionForTheSameKey() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let original = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            let manager = PubkyProfileManager(profileDeleter: { _ in
                XCTFail("A stale deletion must not reach profile storage")
            })
            manager.publicKey = original
            manager.authState = .authenticated
            let session = try XCTUnwrap(manager.currentSession)
            try manager.requireCurrentSession(session)
            manager.publicKey = "pubky" + String(repeating: "o", count: 52)
            XCTAssertThrowsError(try manager.requireCurrentSession(session))
            do {
                try await manager.deleteProfile(expectedSession: session)
                XCTFail("Deletion must reject a replacement identity")
            } catch PubkyServiceError.identityChanged {}
            manager.publicKey = original
            _ = try await manager.adoptRingIdentity(
                pubky: original, loadSecret: { _, _ in secret }, signIn: { _ in }, fetchProfile: { _ in nil }
            )
            XCTAssertEqual(manager.publicKey, original)
            XCTAssertNotEqual(manager.currentSession, session)
            XCTAssertThrowsError(try manager.requireCurrentSession(session))
            do {
                try await manager.deleteProfile(expectedSession: session)
                XCTFail("Deletion must reject a new session for the same key")
            } catch PubkyServiceError.identityChanged {}
        }
    }

    @MainActor
    func testNavigationLookupReadsStoredIdentityWithoutCachedMetadata() async throws {
        let key = "5jsjx1o6fzu6aeeo697r3i5rx15zq41kikcye8wtwdqm4nb4tryo"
        let request = try PubkyAuthRequest.parse(
            url: "pubkyauth://signup_grant?caps=/pub/example/:rw&relay=https://relay.example/inbox/" +
                "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s&cid=paykit.test&cpk=\(key)&hs=\(key)"
        )
        try await withEmptyIdentityStorage {
            for source in ["none", "local", "session", "ring"] {
                for key in [KeychainEntryType.paykitSession, .pubkySecretKey] {
                    try Keychain.delete(key: key)
                }
                AdoptedPubkyReference.current = nil
                switch source {
                case "local": try Keychain.upsert(key: .pubkySecretKey, data: Data("saved-key".utf8))
                case "session": try Keychain.upsert(key: .paykitSession, data: Data("saved-session".utf8))
                case "ring": AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, "saved-ring-key")
                default: break
                }
                let manager = PubkyProfileManager()
                XCTAssertNil(manager.cachedName)
                XCTAssertNil(manager.publicKey)
                let exists = await manager.hasExistingIdentityForNavigation()
                XCTAssertEqual(exists, source != "none", source)
                XCTAssertEqual(manager.hasExistingIdentity, exists, source)
                XCTAssertEqual(PubkyAuthApprovalSheet.requiresIdentityCreation(for: request, profile: manager), source == "none", source)
            }
        }
    }

    @MainActor
    func testNavigationLookupKeepsUnreadableIdentityOnRecoveryWithoutRenderingRead() async throws {
        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            let exists = await manager.hasExistingIdentityForNavigation {
                XCTAssertFalse(Thread.isMainThread)
                throw KeychainError.failedToLoad
            }
            XCTAssertTrue(exists)
            // Empty storage would return false if rendering repeated the lookup.
            XCTAssertTrue(manager.hasExistingIdentity)
        }
    }

    @MainActor
    func testNavigationLookupRetainsIdentityAfterFailedDisconnectAndInvalidatesAfterSuccess() async throws {
        try await withEmptyIdentityStorage {
            try Keychain.upsert(key: .pubkySecretKey, data: Data("saved-key".utf8))
            let manager = PubkyProfileManager()
            let exists = await manager.hasExistingIdentityForNavigation()
            XCTAssertTrue(exists)

            await XCTAssertThrowsErrorAsync {
                try await manager.signOut(performSessionCleanup: { throw KeychainError.failedToDelete })
            }
            XCTAssertTrue(manager.hasExistingIdentity)

            let stillExists = await manager.hasExistingIdentityForNavigation()
            XCTAssertTrue(stillExists)
            try await manager.signOut(performSessionCleanup: { try Keychain.delete(key: .pubkySecretKey) })
            XCTAssertFalse(manager.hasExistingIdentity)
        }
    }

    @MainActor
    func testNavigationLookupSpanningDisconnectDoesNotCacheRemovedIdentity() async throws {
        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            let started = expectation(description: "identity lookup started")
            let resume = DispatchSemaphore(value: 0)
            defer { resume.signal() }
            let lookup = Task {
                await manager.hasExistingIdentityForNavigation {
                    started.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
                    return true
                }
            }
            await fulfillment(of: [started], timeout: 2)
            try await manager.signOut(performSessionCleanup: {})
            resume.signal()
            _ = await lookup.value
            XCTAssertFalse(manager.hasExistingIdentity)
        }
    }

    @MainActor
    func testNavigationLookupDuringDisconnectDoesNotCacheRemovedIdentity() async throws {
        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            let started = expectation(description: "disconnect started")
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            let disconnect = Task {
                try await manager.signOut(performSessionCleanup: {
                    started.fulfill()
                    for await _ in stream {}
                })
            }
            await fulfillment(of: [started], timeout: 2)
            _ = await manager.hasExistingIdentityForNavigation { true }
            continuation.finish()
            try await disconnect.value
            XCTAssertFalse(manager.hasExistingIdentity)
        }
    }

    @MainActor
    private func withEmptyIdentityStorage(_ body: @MainActor () async throws -> Void) async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: "pubky_profile_name")
        UserDefaults.standard.removeObject(forKey: "pubky_profile_deletion")
        let savedReference = AdoptedPubkyReference.current
        let keys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]
        let savedValues = try keys.map { try Keychain.load(key: $0) }
        defer {
            AdoptedPubkyReference.current = savedReference
            for (key, value) in zip(keys, savedValues) {
                if let value {
                    try? Keychain.upsert(key: key, data: value)
                } else {
                    try? Keychain.delete(key: key)
                }
            }
        }
        AdoptedPubkyReference.current = nil
        for key in keys {
            try Keychain.delete(key: key)
        }
        try await body()
    }

    @MainActor
    func testProfileSignInStaysPendingAfterRestoreFailsOrIsDeferred() async throws {
        try await withEmptyIdentityStorage {
            for result: PubkyProfileManager.SessionInitializationResult in [.restorationFailed, .restorationDeferred] {
                let manager = PubkyProfileManager()
                await manager.initialize { result }
                XCTAssertNil(manager.publicKey)
                XCTAssertTrue(manager.isProfileSignInPending, "\(result)")
            }
            let manager = PubkyProfileManager()
            await manager.initialize { .noSession }
            XCTAssertFalse(manager.isProfileSignInPending)
        }
    }

    /// Pubky Ring can have the pubky the wallet's seed gives, as after its recovery words were put into Ring.
    @MainActor
    func testTheRingRowOfTheWalletsOwnPubkySignsInWithItsOwnKeyAndLinksNothing() async throws {
        try await withRowOfTheOwnPubky { manager, pubky, secretKeyHex, seed, signIn in
            // Ring signs for it, which ends a sign-in with a pubky of Ring's.
            PubkyProfileManager.isAdoptedIdentityManagedElsewhere = { true }

            _ = try await manager.adoptRingIdentity(
                pubky: pubky, loadSecret: { _, _ in nil }, signIn: signIn, fetchProfile: { _ in nil }, ownSecretKey: seed
            )

            XCTAssertNil(AdoptedPubkyReference.current)
            XCTAssertEqual(manager.authState, .authenticated)
            XCTAssertFalse(manager.isRingAdoptedIdentity)
            // Which is what Authorized Apps offers "Manage this pubky in Bitkit" with.
            XCTAssertEqual(PaykitManageHere.ownSecretKeyHex(), secretKeyHex)
        }
    }

    @MainActor
    func testRingIsAskedAfterTheOwnPubkyIsSignedInAndAnyAnswerLeavesItSignedIn() async throws {
        for ending: PaykitRingSignIn.Ending in [.signedIn, .cancelled, .failed] {
            try await withRowOfTheOwnPubky { manager, pubky, _, seed, signIn in
                var asked: [String] = []

                _ = try await manager.signInWithRingIdentity(
                    pubky: pubky,
                    askRing: { _ in
                        XCTFail("Ring is asked only once the pubky is signed in")
                        return .cancelled
                    },
                    adopt: {
                        try await manager.adoptRingIdentity(
                            pubky: $0, loadSecret: { _, _ in nil }, signIn: signIn, fetchProfile: { _ in nil }, ownSecretKey: seed
                        )
                    },
                    ownSecretKey: seed,
                    askAsOwn: { mayAsk in
                        try await manager.retryPaykitWallet(
                            mayAsk: mayAsk,
                            start: { WalletError.NotSigner },
                            askRing: {
                                asked.append($0)
                                return ending
                            },
                            isManagedByRing: { _ in true },
                            isSessionRefused: { false }
                        )
                    }
                )
                await manager.ownRingAsk?.value

                XCTAssertEqual(asked, [manager.publicKey], "\(ending)")
                XCTAssertEqual(manager.authState, .authenticated, "\(ending)")
                XCTAssertNil(AdoptedPubkyReference.current, "\(ending)")
                XCTAssertFalse(manager.isRingAdoptedIdentity, "\(ending)")
            }
        }
    }

    /// As linked by an earlier version. Nothing kept of it may hold the own key back once it is unlinked.
    @MainActor
    func testAfterUnlinkingItTheRowSignsInWithTheOwnKey() async throws {
        try isolateKeychain(.paykitEnrollment, .paykitRingNote)
        try await withRowOfTheOwnPubky { manager, pubky, secretKeyHex, seed, signIn in
            AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, pubky)
            manager.publicKey = pubky
            manager.authState = .authenticated
            PaykitRingNote.update(pubky) {
                $0.isSignedElsewhere = true
                $0.isSessionRefused = true
            }

            // What a sign-out clears, which the suite leaves out.
            let savedClear = PubkyProfileManager.clearAppStateAfterSignOut
            PubkyProfileManager.clearAppStateAfterSignOut = { await PubkyProfileManager.clearLocalAppState() }
            defer { PubkyProfileManager.clearAppStateAfterSignOut = savedClear }
            try await manager.signOut(performSessionCleanup: {})

            XCTAssertNil(AdoptedPubkyReference.current)
            XCTAssertNil(PaykitRingNote.load())
            _ = try await manager.signInWithRingIdentity(
                pubky: pubky,
                adopt: {
                    try await manager.adoptRingIdentity(
                        pubky: $0, loadSecret: { _, _ in nil }, signIn: signIn, fetchProfile: { _ in nil }, ownSecretKey: seed
                    )
                },
                ownSecretKey: seed,
                askAsOwn: { _ in }
            )
            XCTAssertNil(AdoptedPubkyReference.current)
            XCTAssertEqual(PaykitManageHere.ownSecretKeyHex(), secretKeyHex)
        }
    }

    @MainActor
    func testRingIsNotAskedOverAnotherScreenOnceTheRowsWasLeft() async throws {
        try await withRowOfTheOwnPubky { manager, pubky, _, seed, _ in
            let visit = PaykitOpenAttempt()
            var asked = 0
            var walletStarts = 0
            let savedStart = PubkyProfileManager.startPaykitWallet
            PubkyProfileManager.startPaykitWallet = { walletStarts += 1 }
            defer { PubkyProfileManager.startPaykitWallet = savedStart }

            _ = try await manager.signInWithRingIdentity(
                pubky: pubky,
                visit: visit,
                adopt: { _ in
                    visit.end()
                    return nil
                },
                ownSecretKey: seed,
                askAsOwn: { _ in asked += 1 }
            )
            await manager.ownRingAsk?.value

            XCTAssertEqual(asked, 0)
            XCTAssertEqual(walletStarts, 1)
        }
    }

    /// The question waits for the homeserver and for the wallet's start before Ring opens for it.
    @MainActor
    func testRingIsNotAskedAfterTheOwnPubkysSignInOnceSomethingElseCameFirst() async throws {
        enum Wait: CaseIterable { case begin, session, start }
        enum Meanwhile: CaseIterable { case nothing, signOut, anotherSignIn, linkedFromRing, wipe, anotherScreen, tryAgain }
        for (wait, meanwhile) in Wait.allCases.flatMap({ wait in Meanwhile.allCases.map { (wait, $0) } }) {
            try await withRowOfTheOwnPubky { manager, pubky, _, seed, signIn in
                let savedAllowsWork = PubkyProfileManager.allowsWalletWork
                defer { PubkyProfileManager.allowsWalletWork = savedAllowsWork }
                var asked: [String] = []
                let isShown = OSAllocatedUnfairLock(initialState: true)

                @MainActor func interrupt(at now: Wait) async {
                    guard now == wait else { return }
                    switch meanwhile {
                    case .nothing: break
                    case .signOut: try? await manager.signOut(performSessionCleanup: {})
                    case .anotherSignIn, .linkedFromRing:
                        try? await manager.signOut(performSessionCleanup: {})
                        let other = String(repeating: "y", count: 52)
                        if meanwhile == .linkedFromRing {
                            AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, other)
                        }
                        manager.publicKey = "pubky\(other)"
                        manager.authState = .authenticated
                    case .wipe: PubkyProfileManager.allowsWalletWork = { false }
                    case .anotherScreen: isShown.withLock { $0 = false }
                    case .tryAgain:
                        try? await manager.retryPaykitWallet(
                            start: { WalletError.NotSigner },
                            askRing: { _ in
                                asked.append("tap")
                                return .cancelled
                            },
                            isManagedByRing: { _ in true },
                            isSessionRefused: { true }
                        )
                    }
                }

                _ = try await manager.signInWithRingIdentity(
                    pubky: pubky,
                    check: { guard isShown.withLock({ $0 }) else { throw CancellationError() } },
                    adopt: {
                        try await manager.adoptRingIdentity(
                            pubky: $0, loadSecret: { _, _ in nil }, signIn: signIn, fetchProfile: { _ in nil }, ownSecretKey: seed
                        )
                    },
                    ownSecretKey: seed,
                    askAsOwn: { mayAsk in
                        await interrupt(at: .begin)
                        try await manager.retryPaykitWallet(
                            mayAsk: mayAsk,
                            start: {
                                await interrupt(at: .start)
                                return WalletError.NotSigner
                            },
                            isRequestOpen: { _ in true },
                            askRing: {
                                asked.append($0)
                                return .cancelled
                            },
                            isManagedByRing: { _ in true },
                            isSessionRefused: {
                                await interrupt(at: .session)
                                return true
                            }
                        )
                    }
                )
                let signedIn = try XCTUnwrap(manager.publicKey)
                await manager.ownRingAsk?.value

                let expected: [String] = switch meanwhile {
                case .nothing: [signedIn]
                case .tryAgain: ["tap"]
                case .signOut, .anotherSignIn, .linkedFromRing, .wipe, .anotherScreen: []
                }
                XCTAssertEqual(asked, expected, "\(meanwhile) at \(wait)")
            }
        }
    }

    @MainActor
    func testTheRingRowOfAPubkyTheSeedDoesNotGiveLinksItFromRing() async throws {
        try await withRowOfTheOwnPubky { manager, _, _, seed, _ in
            let other = String(repeating: "02", count: 32)
            let pubky = try PubkyProfileManager.publicKeyFromSecretKey(other)
            let signedInWith = OSAllocatedUnfairLock(initialState: [String]())

            _ = try await manager.adoptRingIdentity(
                pubky: pubky, loadSecret: { _, _ in other },
                signIn: { key in signedInWith.withLock { $0.append(key) } }, fetchProfile: { _ in nil }, ownSecretKey: seed
            )

            XCTAssertEqual(signedInWith.withLock { $0 }, [other])
            XCTAssertEqual(AdoptedPubkyReference.current?.pubky, pubky)
            XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
        }
    }

    /// Its restore could still be under way with its key, which without its reference would be kept as Bitkit's own.
    @MainActor
    func testTheOwnPubkyIsLinkedFromRingWhileAnotherOneIsLinked() async throws {
        try await withRowOfTheOwnPubky { manager, pubky, secretKeyHex, seed, signIn in
            let other = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32))
            AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, other)
            var adopted: [String] = []

            _ = try await manager.signInWithRingIdentity(
                pubky: pubky, isRequestOpen: { _ in false }, needsApproval: { _ in false },
                adopt: {
                    adopted.append($0)
                    return try await manager.adoptRingIdentity(
                        pubky: $0, loadSecret: { _, _ in secretKeyHex }, signIn: signIn, fetchProfile: { _ in nil }, ownSecretKey: seed
                    )
                },
                ownSecretKey: seed,
                askAsOwn: { _ in XCTFail("It isn't signed in as Bitkit's own") }
            )

            XCTAssertEqual(adopted, [pubky])
            XCTAssertNil(manager.ownRingAsk)
            XCTAssertEqual(AdoptedPubkyReference.current?.pubky, pubky)
            XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
        }
    }

    @MainActor
    func testAFailedSignInWithTheOwnKeyLinksNothing() async throws {
        struct Offline: Error {}
        try await withRowOfTheOwnPubky { manager, pubky, _, seed, _ in
            do {
                _ = try await manager.adoptRingIdentity(
                    pubky: pubky, loadSecret: { _, _ in nil }, signIn: { _ in throw Offline() }, fetchProfile: { _ in nil }, ownSecretKey: seed
                )
                XCTFail("The sign-in failed")
            } catch is Offline {}

            XCTAssertNil(AdoptedPubkyReference.current)
            XCTAssertNil(manager.publicKey)
        }
    }

    @MainActor
    func testARingRowFailsWhileTheSeedCannotBeReadAndNeverLinksByMistake() async throws {
        struct Locked: Error {}
        let unreadable: [(Bitkit.KeychainEntryType) throws -> String?] = [{ _ in throw Locked() }, { _ in nil }]
        for loadKeychainString in unreadable {
            try await withRowOfTheOwnPubky { manager, pubky, secretKeyHex, _, signIn in
                do {
                    _ = try await manager.adoptRingIdentity(
                        pubky: pubky, loadSecret: { _, _ in secretKeyHex }, signIn: signIn, fetchProfile: { _ in nil },
                        ownSecretKey: { try PubkyProfileManager.walletSeedSecretKey(of: $0, loadKeychainString: loadKeychainString) }
                    )
                    XCTFail("Nothing says whose pubky it is")
                } catch {}

                XCTAssertNil(AdoptedPubkyReference.current)
                XCTAssertNil(manager.publicKey)
                XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
            }
        }
    }

    /// No identity, and a wallet whose seed gives `pubky`. `signIn` keeps the key as a real sign-in does for one not linked from Ring.
    @MainActor
    private func withRowOfTheOwnPubky(
        _ body: @MainActor (
            _ manager: PubkyProfileManager, _ pubky: String, _ secretKeyHex: String,
            _ seed: @escaping (String) throws -> String?, _ signIn: @escaping @Sendable (String) async throws -> Void
        ) async throws -> Void
    ) async throws {
        let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let secretKeyHex = try PubkyService.derivePubkySecretKey(mnemonic: mnemonic)
        let pubky = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        let savedCheck = PubkyProfileManager.isAdoptedIdentityManagedElsewhere
        PubkyProfileManager.isAdoptedIdentityManagedElsewhere = { false }
        defer {
            PubkyProfileManager.isAdoptedIdentityManagedElsewhere = savedCheck
            SharedPubkyKeychain.removeAllOwn()
        }
        try await withEmptyIdentityStorage {
            try await body(
                RecoveryProfileManager(), pubky, secretKeyHex,
                { try PubkyProfileManager.walletSeedSecretKey(of: $0) { _ in mnemonic } },
                {
                    guard AdoptedPubkyReference.current == nil else { return }
                    try Keychain.upsert(key: .pubkySecretKey, data: Data($0.utf8))
                }
            )
        }
    }

    /// Signed in with a pubky of Pubky Ring, whose `body` runs with the app's Pubky state set back after it.
    @MainActor
    private func withRingIdentity(_ body: @MainActor (_ manager: PubkyProfileManager, _ publicKey: String) async throws -> Void) async throws {
        try await withEmptyIdentityStorage {
            let key = String(repeating: "y", count: 52)
            // Ring still shares the pubky: without its record, a start drops the identity.
            let record: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: SharedPubkyKeychain.service,
                kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
                kSecAttrAccount as String: "\(SharedPubkyKeychain.ringSourceApp):\(key)",
            ]
            SecItemDelete(record as CFDictionary)
            XCTAssertEqual(SecItemAdd(record.merging([kSecValueData as String: Data([1])]) { $1 } as CFDictionary, nil), errSecSuccess)
            defer { SecItemDelete(record as CFDictionary) }
            AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, key)
            let manager = PubkyProfileManager()
            manager.publicKey = "pubky\(key)"
            manager.authState = .authenticated
            try await body(manager, "pubky\(key)")
        }
    }

    /// The next one can have the same contacts. With Paykit only switched off, what it kept still goes out later.
    @MainActor
    func testWhatIsUnderWayEndsWithTheSignInAndNotBefore() async throws {
        try isolatePaykitStorage()
        let (underWay, contact) = (PaykitActionsUnderWay.shared, PaykitActionsUnderWay.Subject.contact(UUID().uuidString))
        defer { underWay.reset() }
        try await withRingIdentity { manager, _ in
            try await underWay.run(.propose, on: contact) {} isListed: { false }
            await PaykitWalletService.shared.shutdown(identityLeaves: true, keepsPause: true)
            await XCTAssertThrowsErrorAsync {
                try await manager.signOut(performSessionCleanup: { throw KeychainError.failedToDelete })
            }
            XCTAssertEqual(underWay.action(on: contact), .propose, "The pubky stays signed in")

            try await manager.signOut(performSessionCleanup: {})
            XCTAssertNil(underWay.action(on: contact))
        }
        try await withRingIdentity { manager, _ in
            try await underWay.run(.propose, on: contact) {} isListed: { false }
            await manager.disconnectRemovedIdentity(isRemoved: { _ in true }, endSession: {})
            XCTAssertNil(underWay.action(on: contact), "Pubky Ring removed the app")
        }
    }

    @MainActor
    func testARemovalByRingDisconnectsTheProfileAndTellsOnce() async throws {
        try await withRingIdentity { manager, publicKey in
            let calls = TeardownEvents()
            let endSession: @Sendable () async throws -> Void = { calls.record("session ended") }

            await manager.disconnectRemovedIdentity(isRemoved: { _ in false }, endSession: endSession)
            XCTAssertEqual(manager.publicKey, publicKey, "Nothing changes without a kept removal")
            XCTAssertFalse(manager.sessionRestorationFailed)

            await manager.disconnectRemovedIdentity(isRemoved: { $0 == publicKey }, endSession: endSession)
            XCTAssertTrue(manager.sessionRestorationFailed, "The toast of a failed restore")
            XCTAssertNil(manager.publicKey)
            XCTAssertEqual(manager.authState, .idle)
            XCTAssertTrue(manager.isRemovedByRing)
            XCTAssertTrue(manager.isProfileSignInPending)
            XCTAssertTrue(PubkyPublicKeyFormat.matches(AdoptedPubkyReference.current?.pubky, publicKey), "The identity stays")

            manager.sessionRestorationFailed = false
            await manager.disconnectRemovedIdentity(isRemoved: { _ in true }, endSession: endSession)
            XCTAssertFalse(manager.sessionRestorationFailed, "Told once")
            XCTAssertEqual(calls.take(), ["session ended"])
        }
    }

    @MainActor
    func testARemovalLeavesAPubkyMadeInBitkitSignedIn() async throws {
        try await withRingIdentity { manager, publicKey in
            AdoptedPubkyReference.current = nil

            await manager.disconnectRemovedIdentity(isRemoved: { _ in true }, endSession: { XCTFail("Bitkit signs for it itself") })

            XCTAssertEqual(manager.publicKey, publicKey)
            XCTAssertFalse(manager.sessionRestorationFailed)
        }
    }

    @MainActor
    func testARemovalFoundDuringARestoreDisconnectsOnceItEnds() async throws {
        try await withRingIdentity { manager, publicKey in
            manager.publicKey = nil
            manager.authState = .idle
            let (restored, finish) = AsyncStream<Void>.makeStream()
            let restore = Task {
                await manager.initialize {
                    for await _ in restored {}
                    return .restored(publicKey: publicKey)
                }
            }
            while !manager.isRestoringSession {
                await Task.yield()
            }
            let disconnect = Task { await manager.disconnectRemovedIdentity(isRemoved: { _ in true }, endSession: {}) }
            finish.finish()
            await restore.value
            await disconnect.value

            XCTAssertNil(manager.publicKey)
            XCTAssertTrue(manager.sessionRestorationFailed)
        }
    }

    @MainActor
    func testARemovalFoundDuringASessionChangeDisconnectsAndTellsOnceItEnds() async throws {
        try await withRingIdentity { manager, publicKey in
            let calls = TeardownEvents()
            let (begun, begin) = AsyncStream<Void>.makeStream()
            let (held, end) = AsyncStream<Void>.makeStream()
            let change = Task {
                try await manager.adoptRingIdentity(
                    pubky: publicKey, loadSecret: { _, _ in String(repeating: "01", count: 32) },
                    signIn: { _ in
                        begin.finish()
                        for await _ in held {}
                        throw URLError(.notConnectedToInternet)
                    }
                )
            }
            for await _ in begun {}
            // Found by the feed, and once more by a start.
            let disconnects = (0 ..< 2).map { _ in
                Task { await manager.disconnectRemovedIdentity(isRemoved: { _ in true }, endSession: { calls.record("session ended") }) }
            }
            for _ in 0 ..< 10 {
                await Task.yield()
            }
            XCTAssertEqual(manager.publicKey, publicKey, "The change goes on")

            end.finish()
            _ = await change.result
            for disconnect in disconnects {
                await disconnect.value
            }

            XCTAssertNil(manager.publicKey)
            XCTAssertTrue(manager.isRemovedByRing)
            XCTAssertTrue(manager.sessionRestorationFailed)
            XCTAssertEqual(calls.take(), ["session ended"], "Told once")
        }
    }

    @MainActor
    func testARestartAfterARemovalStaysDisconnectedWithoutAnotherToast() async throws {
        try await withRingIdentity { _, _ in
            let manager = PubkyProfileManager()

            await manager.initialize { .removedByRing(isNew: false) }

            XCTAssertFalse(manager.sessionRestorationFailed)
            XCTAssertNil(manager.publicKey)
            XCTAssertTrue(manager.isRemovedByRing)
            XCTAssertTrue(manager.isProfileSignInPending)
            var attempts = 0
            await manager.retrySessionRestoration(
                sleep: { _ in attempts += 1 },
                hasStoredIdentity: { true },
                initializeSession: { .removedByRing(isNew: false) }
            )
            XCTAssertEqual(attempts, 0, "Only the user connects it again")
        }
    }

    @MainActor
    func testARestoreThatFindsTheAccessTakenBackTellsOnce() async throws {
        try await withRingIdentity { _, _ in
            let manager = PubkyProfileManager()

            await manager.initialize { .removedByRing(isNew: true) }

            XCTAssertTrue(manager.sessionRestorationFailed, "The toast of a failed restore")
            XCTAssertNil(manager.publicKey)
            XCTAssertTrue(manager.isRemovedByRing)
            manager.sessionRestorationFailed = false
            await manager.disconnectRemovedIdentity(isRemoved: { _ in true }, endSession: { XCTFail("There is no session any more") })
            XCTAssertFalse(manager.sessionRestorationFailed)
        }
    }

    @MainActor
    func testConnectingAPubkyRingRemovedAsksRingWithoutSigningInFirst() async throws {
        let profile = makeProfile(publicKey: "pubky" + String(repeating: "y", count: 52), name: "Alice")
        var steps: [String] = []

        let adopted = try await PubkyProfileManager().signInWithRingIdentity(
            pubky: profile.publicKey,
            isRequestOpen: { _ in false },
            needsApproval: { $0 == profile.publicKey },
            askRing: { _ in
                steps.append("ask")
                return .signedIn
            },
            adopt: { _ in
                steps.append("adopt")
                return profile
            }
        )

        XCTAssertEqual(steps, ["ask", "adopt"])
        XCTAssertEqual(adopted?.publicKey, profile.publicKey)
    }

    @MainActor
    func testRetryingADisconnectedProfileConnectsThePubkyAgain() async throws {
        try await withRingIdentity { _, publicKey in
            let manager = PubkyProfileManager()
            try await manager.reconnectRemovedIdentity(visit: PaykitOpenAttempt()) { _ in XCTFail("Ring removed nothing") }
            await manager.initialize { .removedByRing(isNew: false) }
            var asked: [String] = []

            try await manager.reconnectRemovedIdentity(visit: PaykitOpenAttempt()) { asked.append($0) }

            XCTAssertEqual(asked.map { "pubky\($0)" }, [publicKey])
        }
    }

    @MainActor
    func testDroppingALostAdoptedIdentityEndsPendingSignIn() async throws {
        try await withEmptyIdentityStorage {
            AdoptedPubkyReference.current = (sourceApp: "missing.test.app", pubky: "pubky\(String(repeating: "m", count: 52))")
            let manager = PubkyProfileManager()

            await manager.initialize { .restorationFailed }

            XCTAssertTrue(manager.adoptedSourceLost)
            XCTAssertFalse(manager.isProfileSignInPending)
        }
    }

    @MainActor
    func testDisconnectingAnUnrestoredProfileEndsPendingSignIn() async throws {
        try await withEmptyIdentityStorage {
            let manager = PubkyProfileManager()
            await manager.initialize { .restorationFailed }
            XCTAssertTrue(manager.isProfileSignInPending)

            try await manager.signOut(performSessionCleanup: {})

            XCTAssertFalse(manager.isProfileSignInPending)
        }
    }

    @MainActor
    func testFailedRestorationPreservesCachedProfile() async {
        let keys = ["pubky_profile_name", "pubky_profile_image_uri"]
        let defaults = UserDefaults.standard
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set("Existing profile", forKey: keys[0])
        defaults.set("pubky://existing/avatar", forKey: keys[1])
        let manager = RecoveryProfileManager()

        await manager.initialize { .restorationFailed }

        XCTAssertTrue(manager.isInitialized)
        XCTAssertTrue(manager.sessionRestorationFailed)
        XCTAssertEqual(manager.authState, .idle)
        XCTAssertNil(manager.publicKey)
        XCTAssertEqual(manager.cachedName, "Existing profile")
        XCTAssertEqual(manager.cachedImageUri, "pubky://existing/avatar")
        XCTAssertEqual(defaults.string(forKey: keys[0]), manager.cachedName)
        XCTAssertEqual(defaults.string(forKey: keys[1]), manager.cachedImageUri)

        manager.sessionRestorationFailed = false
        XCTAssertEqual(Header.profileDestination(for: manager, hasSeenIntro: true), .profile)
        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restored(publicKey: "existing-identity") }
        XCTAssertEqual(manager.publicKey, "existing-identity")
        XCTAssertEqual(manager.cachedName, "Existing profile")
        XCTAssertEqual(manager.cachedImageUri, "pubky://existing/avatar")
    }

    @MainActor
    func testProfileEntryPreservesSavedIdentityWithoutCachedMetadata() throws {
        snapshotAppDefaults("pubky_profile_name")
        UserDefaults.standard.removeObject(forKey: "pubky_profile_name")
        let savedReference = AdoptedPubkyReference.current
        let keys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]
        let savedValues = try keys.map { try Keychain.load(key: $0) }
        defer {
            AdoptedPubkyReference.current = savedReference
            for (key, value) in zip(keys, savedValues) {
                if let value {
                    try? Keychain.upsert(key: key, data: value)
                } else {
                    try? Keychain.delete(key: key)
                }
            }
        }
        for key in keys {
            try Keychain.delete(key: key)
        }
        AdoptedPubkyReference.current = nil
        let manager = RecoveryProfileManager()
        manager.isInitialized = true
        XCTAssertEqual(Header.profileDestination(for: manager, hasSeenIntro: false), .profileIntro)
        XCTAssertEqual(Header.profileDestination(for: manager, hasSeenIntro: true), .pubkyChoice)

        try Keychain.upsert(key: .pubkySecretKey, data: Data("saved-local-key".utf8))
        XCTAssertEqual(Header.profileDestination(for: manager, hasSeenIntro: true), .profile)
        try Keychain.delete(key: .pubkySecretKey)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, "saved-ring-key")
        XCTAssertEqual(Header.profileDestination(for: manager, hasSeenIntro: true), .profile)
    }

    @MainActor
    func testPeriodicRecoveryRestoresIdentityWithoutConnectivityEvent() async {
        let manager = RecoveryProfileManager()
        await manager.initialize { .restorationFailed }
        manager.sessionRestorationFailed = false
        let attempts = SessionRecoveryAttempts()
        let recovered = expectation(description: "saved identity recovered")
        let recovery = Task {
            await manager.retrySessionRestoration(retryDelay: .milliseconds(1), hasStoredIdentity: { true }) {
                guard await attempts.next() >= 3 else { return .restorationFailed }
                return .restored(publicKey: "existing-identity")
            }
            recovered.fulfill()
        }
        defer { recovery.cancel() }
        await fulfillment(of: [recovered], timeout: 3)
        XCTAssertEqual(manager.publicKey, "existing-identity")
        XCTAssertEqual(manager.authState, .authenticated)
        XCTAssertFalse(manager.sessionRestorationFailed)
        XCTAssertNil(manager.initializationErrorMessage)
    }

    @MainActor
    func testPeriodicRecoveryStopsWithoutStoredIdentity() async {
        for initiallyStored in [false, true] {
            let manager = RecoveryProfileManager()
            var hasIdentity = initiallyStored
            var delays: [Duration] = []
            await manager.retrySessionRestoration(
                sleep: { delay in
                    delays.append(delay)
                    hasIdentity = false
                    if delays.count > 1 {
                        XCTFail("Retry must stop after credentials are removed")
                        throw CancellationError()
                    }
                },
                hasStoredIdentity: { hasIdentity },
                initializeSession: { .restorationFailed }
            )
            XCTAssertEqual(delays.count, initiallyStored ? 1 : 0)
        }
    }

    @MainActor
    func testPeriodicRecoveryBacksOffWithJitterAndResetsOnRestart() async {
        let manager = RecoveryProfileManager()
        for multiplier in [0.8, 1.0, 1.2] {
            var delays: [Duration] = []
            await manager.retrySessionRestoration(
                jitter: { multiplier },
                sleep: { delay in
                    delays.append(delay)
                    if delays.count == 8 {
                        throw CancellationError()
                    }
                },
                hasStoredIdentity: { true },
                initializeSession: { .restorationFailed }
            )
            let expected: [Double] = switch multiplier {
            case 0.8: [8, 16, 32, 64, 128, 144, 144, 144]
            case 1.0: [10, 20, 40, 80, 160, 180, 180, 180]
            default: [12, 24, 48, 96, 180, 180, 180, 180]
            }
            XCTAssertEqual(delays, expected.map { .seconds($0) })
        }
    }

    @MainActor
    func testDeferredRecoveryUsesBoundedShortRetriesBeforeBackingOff() async {
        for multiplier in [0.8, 1.0, 1.2] {
            let manager = RecoveryProfileManager()
            let attempts = SessionRecoveryAttempts()
            var delays: [Duration] = []
            await manager.retrySessionRestoration(
                jitter: { multiplier },
                sleep: { delays.append($0) },
                hasStoredIdentity: { true },
                initializeSession: {
                    guard await attempts.next() > 11 else { return .restorationDeferred }
                    return .restored(publicKey: "existing-identity")
                }
            )

            let expected: [Double] = [1] + Array(repeating: 5.0, count: 7) + [10, 20, 40]
            XCTAssertEqual(delays, expected.map { Duration.seconds($0) * multiplier })
            XCTAssertEqual(manager.publicKey, "existing-identity")
            XCTAssertFalse(manager.sessionRestorationFailed)
        }
    }

    @MainActor
    func testDeferredRecoveryKeepsNormalBackoffForInvalidCredentials() async {
        let manager = RecoveryProfileManager()
        let attempts = SessionRecoveryAttempts()
        var delays: [Duration] = []
        await manager.retrySessionRestoration(
            jitter: { 1 },
            sleep: { delays.append($0) },
            hasStoredIdentity: { true },
            initializeSession: {
                switch await attempts.next() {
                case 1: throw PubkyError.ConcurrentUpdate(reason: "Locked")
                case 2: throw PubkyServiceError.authFailed("Invalid credentials")
                default: return .restored(publicKey: "existing-identity")
                }
            }
        )
        XCTAssertEqual(delays, [.seconds(1), .seconds(10)])
        XCTAssertEqual(manager.publicKey, "existing-identity")
    }

    @MainActor
    func testDeferredRecoveryStopsAfterCancellationOrIdentityChange() async throws {
        for changeIdentity in [false, true] {
            let manager = RecoveryProfileManager()
            let sleeping = expectation(description: "waiting before deferred retry")
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            let attempts = SessionRecoveryAttempts()
            let recovery = Task {
                await manager.retrySessionRestoration(
                    sleep: { _ in
                        sleeping.fulfill()
                        for await _ in stream {}
                    },
                    hasStoredIdentity: { true },
                    initializeSession: {
                        let attempt = await attempts.next()
                        XCTAssertEqual(attempt, 1, "Invalidated recovery must not restore another session")
                        return attempt == 1 ? .restorationDeferred : .restored(publicKey: "unexpected-identity")
                    }
                )
            }
            await fulfillment(of: [sleeping], timeout: 2)
            if changeIdentity {
                try await PubkyProfileManager.restoreSessionBackupState(
                    nil,
                    deleteKeychainValue: { _ in },
                    removeOwnSharedRecords: {},
                    forgetSessionAccess: {}
                )
            } else {
                recovery.cancel()
            }
            continuation.finish()
            await recovery.value
            XCTAssertNil(manager.publicKey)
        }
    }

    @MainActor
    func testCancelledRecoveryDoesNotRetryAfterPendingStartup() async {
        let manager = RecoveryProfileManager()
        let started = expectation(description: "startup started")
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let startup = Task {
            await manager.initialize {
                started.fulfill()
                for await _ in stream {}
                return .restorationFailed
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let retryStarted = expectation(description: "recovery waiting for startup")
        let recovery = Task {
            retryStarted.fulfill()
            await manager.retrySessionRestoration(hasStoredIdentity: { true }) {
                XCTFail("Cancelled foreground recovery must not start a session")
                return .restored(publicKey: "existing-identity")
            }
        }
        await fulfillment(of: [retryStarted], timeout: 2)
        recovery.cancel()
        continuation.finish()
        await startup.value
        await recovery.value
        XCTAssertNil(manager.publicKey)
    }

    @MainActor
    func testFailedRingAdoptionKeepsPreviousIdentityAndSession() async throws {
        let savedReference = AdoptedPubkyReference.current
        let savedSession = try Keychain.load(key: .paykitSession)
        defer {
            AdoptedPubkyReference.current = savedReference
            if let savedSession {
                try? Keychain.upsert(key: .paykitSession, data: savedSession)
            } else {
                try? Keychain.delete(key: .paykitSession)
            }
        }
        let identity = "pubky" + String(repeating: "y", count: 52)
        let oldReference = (sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: "previous-ring-identity")
        for previousReference in [nil, oldReference] {
            AdoptedPubkyReference.current = previousReference
            try Keychain.upsert(key: .paykitSession, data: Data("previous-session".utf8))
            let manager = RecoveryProfileManager()
            manager.publicKey = identity
            manager.authState = .authenticated
            do {
                _ = try await manager.adoptRingIdentity(
                    pubky: identity,
                    loadSecret: { _, _ in String(repeating: "02", count: 32) },
                    signIn: { _ in throw PubkyServiceError.authFailed("activation failed") }
                )
                XCTFail("Expected identity activation to fail")
            } catch {
                XCTAssertEqual(error.localizedDescription, PubkyServiceError.authFailed("activation failed").localizedDescription)
            }
            XCTAssertEqual(manager.publicKey, identity)
            XCTAssertEqual(manager.authState, .authenticated)
            XCTAssertEqual(AdoptedPubkyReference.current?.sourceApp, previousReference?.sourceApp)
            XCTAssertEqual(AdoptedPubkyReference.current?.pubky, previousReference?.pubky)
            XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "previous-session")
        }
    }

    @MainActor
    func testFailedRingAdoptionDoesNotRestoreIdentityAfterLocalReset() async throws {
        let savedReference = AdoptedPubkyReference.current
        let keys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]
        let savedCredentials = try keys.map { try Keychain.load(key: $0) }
        let defaults = UserDefaults.standard
        let preferenceKeys = ["pubky_profile_name", "pubky_profile_image_uri", "pubky_profile_setup_pending"]
        let savedPreferences = preferenceKeys.map { defaults.object(forKey: $0) }
        defer {
            AdoptedPubkyReference.current = savedReference
            for (key, value) in zip(preferenceKeys, savedPreferences) {
                defaults.set(value, forKey: key)
            }
            for (key, value) in zip(keys, savedCredentials) {
                if let value {
                    try? Keychain.upsert(key: key, data: value)
                } else {
                    try? Keychain.delete(key: key)
                }
            }
        }
        for key in keys {
            try Keychain.delete(key: key)
        }
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, "previous-ring-identity")
        let started = expectation(description: "Ring sign-in started")
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let manager = RecoveryProfileManager()
        let adoption = Task {
            do {
                _ = try await manager.adoptRingIdentity(
                    pubky: "pending-ring-identity",
                    loadSecret: { _, _ in String(repeating: "02", count: 32) },
                    signIn: { _ in
                        started.fulfill()
                        for await _ in stream {}
                        throw PubkyServiceError.authFailed("sign-in failed")
                    }
                )
                XCTFail("Expected sign-in failure")
            } catch {
                XCTAssertEqual(error.localizedDescription, PubkyServiceError.authFailed("sign-in failed").localizedDescription)
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let savedStop = PubkyProfileManager.stopPaykitWallet
        defer { PubkyProfileManager.stopPaykitWallet = savedStop }
        var walletStops = 0
        PubkyProfileManager.stopPaykitWallet = { _ in walletStops += 1 }
        await PubkyProfileManager.clearLocalState()
        XCTAssertEqual(walletStops, 1, "The Paykit wallet stops before the identity's session goes")
        XCTAssertNil(AdoptedPubkyReference.current)
        continuation.finish()
        await adoption.value

        XCTAssertNil(AdoptedPubkyReference.current)
        XCTAssertFalse(try PubkyProfileManager.hasStoredIdentity())
        await manager.restoreSessionIfNeeded(initializeSession: {
            XCTFail("Reset must not leave a Ring identity available for automatic recovery")
            return .restorationFailed
        })
    }

    @MainActor
    func testFailedRingAdoptionRestoresPreviousIdentityAfterFailedSignOut() async throws {
        let savedReference = AdoptedPubkyReference.current
        let savedSession = try Keychain.load(key: .paykitSession)
        defer {
            AdoptedPubkyReference.current = savedReference
            if let savedSession {
                try? Keychain.upsert(key: .paykitSession, data: savedSession)
            } else {
                try? Keychain.delete(key: .paykitSession)
            }
        }
        let identity = "pubky" + String(repeating: "y", count: 52)
        let previousReference = (sourceApp: SharedPubkyKeychain.ringSourceApp, pubky: "previous-ring-identity")
        AdoptedPubkyReference.current = previousReference
        try Keychain.upsert(key: .paykitSession, data: Data("previous-session".utf8))
        let adoptionStarted = expectation(description: "Ring sign-in started")
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let manager = RecoveryProfileManager()
        manager.publicKey = identity
        manager.authState = .authenticated
        let adoption = Task {
            do {
                _ = try await manager.adoptRingIdentity(
                    pubky: identity,
                    loadSecret: { _, _ in String(repeating: "02", count: 32) },
                    signIn: { _ in
                        adoptionStarted.fulfill()
                        for await _ in stream {}
                        throw PubkyServiceError.authFailed("sign-in failed")
                    }
                )
                XCTFail("Expected sign-in failure")
            } catch {
                XCTAssertEqual(error.localizedDescription, PubkyServiceError.authFailed("sign-in failed").localizedDescription)
            }
        }
        await fulfillment(of: [adoptionStarted], timeout: 2)

        do {
            try await manager.signOut(performSessionCleanup: {
                throw PubkyServiceError.authFailed("sign-out failed")
            })
            XCTFail("Expected sign-out failure")
        } catch {
            XCTAssertEqual(error.localizedDescription, PubkyServiceError.authFailed("sign-out failed").localizedDescription)
        }
        XCTAssertEqual(AdoptedPubkyReference.current?.pubky, identity)

        continuation.finish()
        await adoption.value

        XCTAssertEqual(AdoptedPubkyReference.current?.sourceApp, previousReference.sourceApp)
        XCTAssertEqual(AdoptedPubkyReference.current?.pubky, previousReference.pubky)
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "previous-session")
        XCTAssertEqual(manager.publicKey, identity)
        XCTAssertEqual(manager.authState, .authenticated)
    }

    @MainActor
    func testConcurrentRingAdoptionIsRejected() async throws {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        AdoptedPubkyReference.current = nil
        let adoptionStarted = expectation(description: "Ring sign-in started")
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let manager = RecoveryProfileManager()
        let adoption = Task {
            do {
                _ = try await manager.adoptRingIdentity(
                    pubky: "first-ring-identity",
                    loadSecret: { _, _ in String(repeating: "02", count: 32) },
                    signIn: { _ in
                        adoptionStarted.fulfill()
                        for await _ in stream {}
                        throw PubkyServiceError.authFailed("sign-in failed")
                    }
                )
                XCTFail("Expected sign-in failure")
            } catch {
                XCTAssertEqual(error.localizedDescription, PubkyServiceError.authFailed("sign-in failed").localizedDescription)
            }
        }
        await fulfillment(of: [adoptionStarted], timeout: 2)

        do {
            _ = try await manager.adoptRingIdentity(
                pubky: "first-ring-identity",
                loadSecret: { _, _ in String(repeating: "03", count: 32) },
                signIn: { _ in XCTFail("Concurrent Ring adoption must not sign in") }
            )
            XCTFail("Expected concurrent Ring adoption to be rejected")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                PubkyServiceError.authFailed("Pubky Ring sign-in already in progress").localizedDescription
            )
        }

        continuation.finish()
        await adoption.value
        XCTAssertNil(AdoptedPubkyReference.current)
    }

    @MainActor
    func testRingAdoptionDropsLateProfileAfterSessionTeardown() async throws {
        let savedReference = AdoptedPubkyReference.current
        let keychainKeys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]
        let savedCredentials = try keychainKeys.map { try Keychain.load(key: $0) }
        let defaults = UserDefaults.standard
        let preferenceKeys = ["pubky_profile_name", "pubky_profile_image_uri", "pubky_profile_setup_pending"]
        let savedPreferences = preferenceKeys.map { defaults.object(forKey: $0) }
        defer {
            AdoptedPubkyReference.current = savedReference
            for (key, value) in zip(preferenceKeys, savedPreferences) {
                defaults.set(value, forKey: key)
            }
            for (key, value) in zip(keychainKeys, savedCredentials) {
                if let value {
                    try? Keychain.upsert(key: key, data: value)
                } else {
                    try? Keychain.delete(key: key)
                }
            }
        }

        for teardown in [RingAdoptionTeardown.signOut, .reset] {
            preferenceKeys.forEach { defaults.removeObject(forKey: $0) }
            AdoptedPubkyReference.current = nil
            let manager = RecoveryProfileManager()
            let profileFetchStarted = expectation(description: "Ring profile fetch started")
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            let adoption = Task {
                try await manager.adoptRingIdentity(
                    pubky: "pending-ring-identity",
                    loadSecret: { _, _ in String(repeating: "02", count: 32) },
                    signIn: { _ in },
                    fetchProfile: { publicKey in
                        profileFetchStarted.fulfill()
                        for await _ in stream {}
                        return PubkyProfile(
                            publicKey: publicKey,
                            name: "Late profile",
                            bio: "",
                            imageUrl: "pubky://late/avatar",
                            links: [],
                            status: nil
                        )
                    }
                )
            }
            await fulfillment(of: [profileFetchStarted], timeout: 2)

            switch teardown {
            case .signOut:
                try await manager.signOut(performSessionCleanup: {})
            case .reset:
                await PubkyProfileManager.clearLocalState()
            }

            continuation.finish()
            do {
                _ = try await adoption.value
                XCTFail("Expected abandoned Ring adoption to stop")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertNil(manager.profile)
            XCTAssertNil(defaults.string(forKey: "pubky_profile_name"))
            XCTAssertNil(defaults.string(forKey: "pubky_profile_image_uri"))
            XCTAssertFalse(defaults.bool(forKey: "pubky_profile_setup_pending"))
        }
    }

    /// Its Paykit wallet would stay open under the other pubky.
    @MainActor
    func testAnotherPubkyIsNotAdoptedOverTheSignedInOne() async throws {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        let identity = "pubky" + String(repeating: "y", count: 52)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, identity)
        let manager = RecoveryProfileManager()
        manager.publicKey = identity
        manager.authState = .authenticated

        do {
            _ = try await manager.adoptRingIdentity(
                pubky: "pubky" + String(repeating: "o", count: 52),
                loadSecret: { _, _ in
                    XCTFail("The other pubky's key isn't needed")
                    return nil
                },
                signIn: { _ in XCTFail("The user has to sign out first") }
            )
            XCTFail("Expected the adoption to be refused")
        } catch PubkyServiceError.identityChanged {}

        XCTAssertEqual(manager.publicKey, identity)
        XCTAssertEqual(manager.authState, .authenticated)
        XCTAssertEqual(AdoptedPubkyReference.current?.pubky, identity)
        XCTAssertFalse(manager.isAdoptingRingIdentity)
    }

    @MainActor
    func testRingAdoptionWithoutProfileStartsProfileSetup() async throws {
        let savedReference = AdoptedPubkyReference.current
        let defaults = UserDefaults.standard
        let savedPending = defaults.object(forKey: "pubky_profile_setup_pending")
        defer {
            AdoptedPubkyReference.current = savedReference
            defaults.set(savedPending, forKey: "pubky_profile_setup_pending")
        }
        AdoptedPubkyReference.current = nil
        defaults.removeObject(forKey: "pubky_profile_setup_pending")
        let manager = RecoveryProfileManager()

        let adoptedProfile = try await manager.adoptRingIdentity(
            pubky: "new-ring-identity",
            loadSecret: { _, _ in String(repeating: "02", count: 32) },
            signIn: { _ in },
            fetchProfile: { _ in nil }
        )

        XCTAssertNil(adoptedProfile)
        XCTAssertNotNil(manager.publicKey)
        XCTAssertEqual(manager.authState, .authenticated)
        XCTAssertTrue(manager.isProfileSetupPending)
    }

    /// The wallet opens before anything says whether the pubky has a profile. Create Profile opens only once it has none.
    @MainActor
    func testARingSignInPublishesNoEndpointsBeforeItsProfileIsFound() async {
        enum SignInResult { case profile, noProfile, failure }
        let savedReference = AdoptedPubkyReference.current
        let savedCheck = PubkyProfileManager.isAdoptedIdentityManagedElsewhere
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer {
            AdoptedPubkyReference.current = savedReference
            PubkyProfileManager.isAdoptedIdentityManagedElsewhere = savedCheck
            PubkyProfileManager.publishPublicEndpoints = publish
        }
        for (result, isSignedIn) in [(SignInResult.profile, false), (.noProfile, false), (.failure, false), (.profile, true)] {
            let name = "\(result) signed in: \(isSignedIn)"
            await withRestoredProfileDefaults(case: name) {
                AdoptedPubkyReference.current = nil
                UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
                UserDefaults.standard.set(false, forKey: "pubky_profile_deletion")
                let manager = RecoveryProfileManager()
                if isSignedIn {
                    manager.publicKey = ringKeyA
                }
                let steps = TeardownEvents()
                let note: @MainActor @Sendable (String) -> Void = { step in
                    let isPublishing = PaykitPublicEndpoints.isPublishing(isEnabled: true)
                    steps.record("\(step), publishing: \(isPublishing), pending: \(manager.isProfileSetupPending)")
                }
                PubkyProfileManager.isAdoptedIdentityManagedElsewhere = {
                    note("wallet opened")
                    return result == .failure
                }
                PubkyProfileManager.publishPublicEndpoints = { note("publish") }
                let profile = makeProfile(publicKey: ringKeyA, name: "Alice")

                do {
                    _ = try await manager.adoptRingIdentity(
                        pubky: ringKeyA,
                        loadSecret: { _, _ in String(repeating: "02", count: 32) },
                        signIn: { _ in },
                        signOut: {},
                        fetchProfile: { _ in
                            await note("looked up")
                            return result == .profile ? profile : nil
                        }
                    )
                    XCTAssertNotEqual(result, .failure)
                } catch is PubkyProfileManager.RingManagesIdentity {
                    XCTAssertEqual(result, .failure)
                }
                note("done")

                let expected = switch (result, isSignedIn) {
                case (.profile, false): [
                        "wallet opened, publishing: false, pending: false", "looked up, publishing: false, pending: false",
                        "publish, publishing: true, pending: false", "done, publishing: true, pending: false",
                    ]
                case (.noProfile, _): [
                        "wallet opened, publishing: false, pending: false", "looked up, publishing: false, pending: false",
                        "done, publishing: false, pending: true",
                    ]
                case (.failure, _): ["wallet opened, publishing: false, pending: false", "done, publishing: true, pending: false"]
                // Its endpoints are out already, and stay.
                case (.profile, true): [
                        "wallet opened, publishing: true, pending: false", "looked up, publishing: true, pending: false",
                        "publish, publishing: true, pending: false", "done, publishing: true, pending: false",
                    ]
                }
                XCTAssertEqual(steps.take(), expected, name)
            }
        }
    }

    @MainActor
    func testAPubkyAnotherInstallationManagesIsLeftAsItWas() async throws {
        TeardownSeams.stub()
        let savedReference = AdoptedPubkyReference.current
        let savedCheck = PubkyProfileManager.isAdoptedIdentityManagedElsewhere
        defer {
            AdoptedPubkyReference.current = savedReference
            PubkyProfileManager.isAdoptedIdentityManagedElsewhere = savedCheck
            TeardownSeams.restore()
        }
        AdoptedPubkyReference.current = nil
        let calls = TeardownEvents()
        PubkyProfileManager.beginProfileTeardown = { calls.record("teardown") }
        PubkyProfileManager.stopPaykitWallet = { _ in
            XCTAssertNil(AdoptedPubkyReference.current, "No start may find the pubky any more")
            calls.record("wallet stopped")
        }
        PubkyProfileManager.endProfileTeardown = { calls.record("teardown over") }
        PubkyProfileManager.isAdoptedIdentityManagedElsewhere = {
            XCTAssertEqual(AdoptedPubkyReference.current?.pubky, "ring-identity", "Asked while the pubky is the current one")
            calls.record("asked")
            return true
        }
        let manager = PubkyProfileManager()

        do {
            _ = try await manager.adoptRingIdentity(
                pubky: "ring-identity",
                loadSecret: { _, _ in String(repeating: "02", count: 32) },
                signIn: { _ in calls.record("signed in") },
                signOut: { calls.record("signed out") },
                fetchProfile: { _ in
                    XCTFail("The sign-in ends before the profile")
                    return nil
                }
            )
            XCTFail("Bitkit may not sign in by itself")
        } catch is PubkyProfileManager.RingManagesIdentity {}

        XCTAssertEqual(calls.take(), ["signed in", "asked", "teardown", "wallet stopped", "signed out", "teardown over"])
        XCTAssertNil(AdoptedPubkyReference.current)
        XCTAssertNil(manager.publicKey)
        XCTAssertFalse(manager.isAuthenticated)
        XCTAssertFalse(manager.isAdoptingRingIdentity)
    }

    /// Paykit's answer can take 20 seconds.
    @MainActor
    func testARingSignInEndsWhenAWipeCameWhilePaykitAnswered() async throws {
        TeardownSeams.stub()
        let savedReference = AdoptedPubkyReference.current
        let savedCheck = PubkyProfileManager.isAdoptedIdentityManagedElsewhere
        defer {
            AdoptedPubkyReference.current = savedReference
            PubkyProfileManager.isAdoptedIdentityManagedElsewhere = savedCheck
            TeardownSeams.restore()
        }
        for isManaged in [false, true] {
            AdoptedPubkyReference.current = nil
            PubkyProfileManager.isAdoptedIdentityManagedElsewhere = {
                await PubkyProfileManager.clearLocalState(forgetSessionAccess: {}, clearAppState: { AdoptedPubkyReference.current = nil })
                return isManaged
            }
            let manager = PubkyProfileManager()

            do {
                _ = try await manager.adoptRingIdentity(
                    pubky: "ring-identity",
                    loadSecret: { _, _ in String(repeating: "02", count: 32) },
                    signIn: { _ in },
                    signOut: { XCTFail("The session may be the next identity's by now") },
                    fetchProfile: { _ in nil }
                )
                XCTFail("The identity is gone")
            } catch is CancellationError {}

            XCTAssertNil(manager.publicKey)
            XCTAssertNil(AdoptedPubkyReference.current)
        }
    }

    @MainActor
    func testRingIsAskedOnlyForAPubkyItManages() async {
        let profile = makeProfile(publicKey: "pubky" + String(repeating: "y", count: 52), name: "Alice")
        func signIn(
            isManaged: Bool, isOpen: Bool = false, ending: PaykitRingSignIn.Ending = .signedIn,
            refusal: Error = PubkyProfileManager.RingManagesIdentity(), staysRefused: Bool = false
        ) async -> ([String], Error?) {
            let manager = PubkyProfileManager()
            var steps: [String] = []
            do {
                let adopted = try await manager.signInWithRingIdentity(
                    pubky: profile.publicKey,
                    isRequestOpen: { _ in isOpen },
                    askRing: { _ in
                        steps.append("ask")
                        return ending
                    },
                    adopt: { _ in
                        steps.append("adopt")
                        // Once Ring approved Bitkit, its wallet opens with that approval.
                        guard !isManaged || steps.contains("ask") && !staysRefused else { throw refusal }
                        return profile
                    }
                )
                XCTAssertEqual(adopted?.publicKey, profile.publicKey)
                return (steps, nil)
            } catch {
                return (steps, error)
            }
        }

        let own = await signIn(isManaged: false)
        XCTAssertEqual(own.0, ["adopt"])
        XCTAssertNil(own.1)
        let managed = await signIn(isManaged: true)
        XCTAssertEqual(managed.0, ["adopt", "ask", "adopt"])
        XCTAssertNil(managed.1)
        let removed = await signIn(isManaged: true, refusal: PaykitRingRemoval.RemovedByRing())
        XCTAssertEqual(removed.0, ["adopt", "ask", "adopt"], "The approval from before was taken back in Ring")
        XCTAssertNil(removed.1)
        let open = await signIn(isManaged: true, isOpen: true)
        XCTAssertEqual(open.0, ["ask", "adopt"], "An open request goes on without another look")
        let cancelled = await signIn(isManaged: true, ending: .cancelled)
        XCTAssertEqual(cancelled.0, ["adopt", "ask"])
        XCTAssertTrue(cancelled.1 is CancellationError, "Nothing to show")
        let failed = await signIn(isManaged: true, ending: .failed)
        XCTAssertTrue(failed.1 is PaykitRingSignIn.Failed)
        for refusal in [PubkyProfileManager.RingManagesIdentity(), PaykitRingRemoval.RemovedByRing()] as [Error] {
            let refused = await signIn(isManaged: true, refusal: refusal, staysRefused: true)
            XCTAssertEqual(refused.0, ["adopt", "ask", "adopt"])
            XCTAssertTrue(refused.1 is PaykitRingSignIn.Failed, "The user reads why nothing happened: \(refusal)")
        }
    }

    @MainActor
    func testRingStaysClosedOnceTheUserLeftTheScreen() async {
        let profile = makeProfile(publicKey: "pubky" + String(repeating: "y", count: 52), name: "Alice")
        for isOpen in [false, true] {
            let visit = PaykitOpenAttempt()
            do {
                _ = try await PubkyProfileManager().signInWithRingIdentity(
                    pubky: profile.publicKey, visit: visit,
                    isRequestOpen: { _ in
                        if isOpen {
                            visit.end()
                        }
                        return isOpen
                    },
                    askRing: { _ in
                        XCTFail("Ring would open over the next screen")
                        return .signedIn
                    },
                    adopt: { _ in
                        visit.end()
                        throw PubkyProfileManager.RingManagesIdentity()
                    }
                )
                XCTFail("Bitkit may not sign in by itself")
            } catch {
                XCTAssertTrue(error is CancellationError, "Nothing to show")
            }
        }
    }

    @MainActor
    func testAPubkyBitkitManagesIsSignedInAlsoAfterTheUserLeftTheScreen() async throws {
        let profile = makeProfile(publicKey: "pubky" + String(repeating: "y", count: 52), name: "Alice")
        let visit = PaykitOpenAttempt()

        let adopted = try await PubkyProfileManager().signInWithRingIdentity(
            pubky: profile.publicKey, visit: visit,
            isRequestOpen: { _ in false },
            askRing: { _ in
                XCTFail("Ring has no say over it")
                return .failed
            },
            adopt: { _ in
                visit.end()
                return profile
            }
        )

        XCTAssertEqual(adopted?.publicKey, profile.publicKey)
    }

    @MainActor
    func testARetryAsksRingOnlyWhileAnotherInstallationSignsForItsPubky() async {
        let savedReference = AdoptedPubkyReference.current
        let savedRenew = PubkyProfileManager.renewSession
        defer {
            AdoptedPubkyReference.current = savedReference
            PubkyProfileManager.renewSession = savedRenew
        }
        var renewals = 0
        PubkyProfileManager.renewSession = { _ in renewals += 1 }
        let key = String(repeating: "y", count: 52)
        func retry(_ failure: Error?, isRing: Bool = true, ending: PaykitRingSignIn.Ending = .signedIn) async -> ([String], Error?) {
            AdoptedPubkyReference.current = isRing ? (SharedPubkyKeychain.ringSourceApp, key) : nil
            let manager = PubkyProfileManager()
            manager.publicKey = "pubky\(key)"
            var steps: [String] = []
            do {
                try await manager.retryPaykitWallet(
                    start: {
                        steps.append("start")
                        // Once Ring approved Bitkit, the wallet opens with that approval.
                        return steps.contains("ask") ? nil : failure
                    },
                    isRequestOpen: { _ in false },
                    askRing: {
                        XCTAssertEqual($0, key)
                        steps.append("ask")
                        return ending
                    }
                )
                return (steps, nil)
            } catch {
                return (steps, error)
            }
        }

        for failure in [WalletError.NotSigner, .SignerRestoreRequired] {
            let managed = await retry(failure)
            XCTAssertEqual(managed.0, ["start", "ask", "start"])
            XCTAssertNil(managed.1)
            let own = await retry(failure, isRing: false)
            XCTAssertEqual(own.0, ["start"], "Ring has no say over a pubky made in Bitkit")
        }
        for failure in [nil, WalletError.RuntimeUnavailable] {
            let quiet = await retry(failure)
            XCTAssertEqual(quiet.0, ["start"])
            XCTAssertNil(quiet.1)
        }
        let cancelled = await retry(WalletError.NotSigner, ending: .cancelled)
        XCTAssertEqual(cancelled.0, ["start", "ask"])
        XCTAssertTrue(cancelled.1 is CancellationError, "Nothing to show")
        let failed = await retry(WalletError.NotSigner, ending: .failed)
        XCTAssertTrue(failed.1 is PaykitRingSignIn.Failed)
        XCTAssertEqual(renewals, 2, "Only once Ring approved Bitkit, which leaves no session stored")
    }

    @MainActor
    func testARetryRingApprovedButAnotherInstallationStillSignsForSaysToTryAgain() async {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        let key = String(repeating: "y", count: 52)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, key)
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky\(key)"

        do {
            try await manager.retryPaykitWallet(
                start: { WalletError.NotSigner }, isRequestOpen: { _ in false }, askRing: { _ in .signedIn }
            )
            XCTFail("The wallet is still closed")
        } catch {
            XCTAssertEqual(AppViewModel.toastDescription(for: error), t("other__try_again"))
        }
    }

    /// A sign-out, or another pubky signed in, during any of a retry's waits.
    @MainActor
    func testARetryEndsWithTheSignInItBelongsTo() async {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        let key = String(repeating: "y", count: 52)
        for endsWhile in ["looking", "starting", "asking", "failing"] {
            AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, key)
            let manager = PubkyProfileManager()
            manager.publicKey = "pubky\(key)"
            var steps: [String] = []
            func reached(_ step: String) {
                steps.append(step)
                if step == endsWhile {
                    manager.publicKey = nil
                }
            }
            do {
                try await manager.retryPaykitWallet(
                    start: {
                        reached("starting")
                        return WalletError.NotSigner
                    },
                    isRequestOpen: { _ in
                        reached("looking")
                        return false
                    },
                    askRing: { _ in
                        reached("asking")
                        if endsWhile == "failing" {
                            reached("failing")
                            return .failed
                        }
                        return .signedIn
                    }
                )
                XCTFail("Ended while \(endsWhile)")
            } catch {
                XCTAssertTrue(error is CancellationError, "Nothing to show, ended while \(endsWhile)")
            }
            XCTAssertEqual(steps.last, endsWhile)
        }
    }

    @MainActor
    func testARetryLeavesRingClosedOnceTheUserLeftTheContacts() async {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        let key = String(repeating: "y", count: 52)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, key)
        let manager = PubkyProfileManager()
        manager.publicKey = "pubky\(key)"
        let visit = PaykitOpenAttempt()

        do {
            try await manager.retryPaykitWallet(
                visit: visit,
                start: {
                    visit.end()
                    return WalletError.NotSigner
                },
                isRequestOpen: { _ in false },
                askRing: { _ in
                    XCTFail("Ring would open over the next screen")
                    return .signedIn
                }
            )
            XCTFail("Another installation signs for the pubky")
        } catch {
            XCTAssertTrue(error is CancellationError, "Nothing to show")
        }
    }

    /// Ring answered after a retry whose wait had ended: Bitkit was closed, or the user left Contacts.
    @MainActor
    func testAnApprovalForThePubkySignedInOpensItsWallet() async throws {
        let (savedStart, savedRenew) = (PubkyProfileManager.startPaykitWallet, PubkyProfileManager.renewSession)
        defer { (PubkyProfileManager.startPaykitWallet, PubkyProfileManager.renewSession) = (savedStart, savedRenew) }
        var starts = 0
        var renewed: [String] = []
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        PubkyProfileManager.renewSession = { renewed.append($0) }
        let pubky = "pubky" + String(repeating: "y", count: 52)
        let manager = PubkyProfileManager()
        manager.isInitialized = true
        manager.publicKey = pubky

        let result = try await manager.resumeRingSignIn(
            resume: { (pubky, .signedIn) }, adopt: { _ in XCTFail("It is signed in already") }
        )
        XCTAssertEqual(result, .walletOpened)
        XCTAssertEqual(starts, 1)

        do {
            _ = try await manager.resumeRingSignIn(resume: { (pubky, .failed) })
            XCTFail("A failure must reach the user")
        } catch is PaykitRingSignIn.Failed {}
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(renewed, [pubky])
    }

    @MainActor
    func testASignInThroughRingLeftOpenSignsInOnceRingApprovedBitkit() async throws {
        TeardownSeams.stub()
        defer { TeardownSeams.restore() }
        let (pubky, other) = ("pubky" + String(repeating: "y", count: 52), "pubky" + String(repeating: "b", count: 52))
        func adopted(_ ending: PaykitRingSignIn.Ending?, signedIn: String? = nil, isInitialized: Bool = true) async throws -> [String] {
            let manager = PubkyProfileManager()
            manager.isInitialized = isInitialized
            manager.publicKey = signedIn
            var adopted: [String] = []
            let result = try await manager.resumeRingSignIn(resume: { ending.map { (pubky, $0) } }, adopt: { adopted.append($0) })
            let isWalletOpened = ending == .signedIn && isInitialized && signedIn == pubky
            XCTAssertEqual(result, adopted.isEmpty ? (isWalletOpened ? .walletOpened : nil) : .signedIn)
            return adopted
        }

        let approved = try await adopted(.signedIn)
        XCTAssertEqual(approved, [pubky])
        let quiet = try await [
            adopted(nil), adopted(.cancelled), adopted(.signedIn, signedIn: pubky), adopted(.failed, signedIn: other),
            adopted(.signedIn, isInitialized: false), adopted(.signedIn, signedIn: other),
        ]
        XCTAssertEqual(quiet, Array(repeating: [], count: 6))
        do {
            _ = try await adopted(.failed)
            XCTFail("A failure must reach the user")
        } catch {
            XCTAssertTrue(error is PaykitRingSignIn.Failed)
        }
    }

    /// A shop that waited over a lock for Bitkit's own approval gets no turn when Ring didn't give it.
    @MainActor
    func testASignInThroughRingThatEndsTakesTheShopThatWaitedForItAlong() async throws {
        for (ending, isKept) in [(PaykitRingSignIn.Ending.cancelled, false), (.failed, false), (nil, true)] {
            let ring = FakeRing()
            let shops = ring.approval()
            try? await shops.signIn(
                link: shopTestAuthUrl(), pubky: ring.pubky, choice: .init(accountName: "Shop"), isLockedSince: { true }
            ) { throw CancellationError() }
            XCTAssertNotNil(try ring.state())
            let manager = PubkyProfileManager()
            manager.isInitialized = true

            _ = try? await manager.resumeRingSignIn(resume: { ending.map { (ring.pubky, $0) } }, shops: shops)

            XCTAssertEqual(try ring.state() != nil, isKept)
            XCTAssertEqual(shops.signedIn()?.ending, isKept ? .signedIn : nil)
        }
    }

    /// Ring's approval arrives while the app goes on by itself, at launch or at Ring's return.
    @MainActor
    func testARingApprovalAfterTheIdentityChangedSignsNothingIn() async throws {
        TeardownSeams.stub()
        defer { TeardownSeams.restore() }
        let manager = PubkyProfileManager()
        manager.isInitialized = true

        let result = try await manager.resumeRingSignIn(resume: {
            await PubkyProfileManager.clearLocalState(forgetSessionAccess: {}, clearAppState: {})
            return ("pubky" + String(repeating: "y", count: 52), .signedIn)
        }, adopt: { _ in XCTFail("A sign-out or a wipe came first") })

        XCTAssertNil(result)
        XCTAssertNil(manager.publicKey)
    }

    @MainActor
    func testScheduledInitializationReturnsWhilePendingAndSharesAwaitedRecovery() async {
        let manager = RecoveryProfileManager()
        manager.publicKey = "previous-identity"
        manager.authState = .authenticated
        let started = expectation(description: "retained initialization started")
        let (stream, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        manager.scheduleInitializationAfterRestore {
            started.fulfill()
            for await _ in stream {}
            return .restored(publicKey: "restored-identity")
        }
        XCTAssertTrue(manager.isRestoringSession)
        XCTAssertNil(manager.currentSession)
        XCTAssertNil(manager.automaticPaykitSession)
        XCTAssertEqual(manager.authState, .idle)
        await fulfillment(of: [started], timeout: 2)
        manager.scheduleInitializationAfterRestore {
            XCTFail("Overlapping scheduling must share the retained operation")
            return .noSession
        }
        let waiting = Task {
            await manager.initialize {
                XCTFail("Awaited initialization must share the retained operation")
                return .noSession
            }
        }
        await Task.yield()
        release.finish()
        await waiting.value
        XCTAssertEqual(manager.publicKey, "restored-identity")
        XCTAssertFalse(manager.isRestoringSession)
    }

    @MainActor
    func testAContactChangeWithoutASessionSaysWhy() async {
        let manager = RecoveryProfileManager()
        let app = AppViewModel()
        ToastWindowManager.shared.hideToast()
        defer { ToastWindowManager.shared.hideToast() }
        var shownToasts: [String] = []
        let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0.title) }
        defer { subscription.cancel() }

        XCTAssertNil(app.sessionForContactChange(manager))
        XCTAssertEqual(shownToasts, [t("pubky_auth__no_identity")])

        let (stream, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        manager.scheduleInitializationAfterRestore {
            for await _ in stream {}
            return .restored(publicKey: "restored-identity")
        }
        XCTAssertNil(app.sessionForContactChange(manager))
        XCTAssertEqual(shownToasts.last, t("profile__choice_loading_profile"))

        release.finish()
        await manager.initialize { .noSession }
        XCTAssertEqual(app.sessionForContactChange(manager)?.session.publicKey, "restored-identity")
        XCTAssertEqual(shownToasts.count, 2)
    }

    @MainActor
    func testScheduledInitializationCannotApplyAfterIdentityReplacement() async throws {
        let manager = RecoveryProfileManager()
        let started = expectation(description: "scheduled initialization started")
        let (stream, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        manager.scheduleInitializationAfterRestore {
            started.fulfill()
            for await _ in stream {}
            return .restored(publicKey: "old-identity")
        }
        await fulfillment(of: [started], timeout: 2)
        let completion = Task { await manager.initialize { .noSession } }
        try await PubkyProfileManager.restoreSessionBackupState(
            nil,
            deleteKeychainValue: { _ in },
            removeOwnSharedRecords: {},
            forgetSessionAccess: {
                release.finish()
                await completion.value
            }
        )
        XCTAssertNil(manager.currentSession)
        XCTAssertEqual(manager.authState, .idle)
        XCTAssertFalse(manager.isRestoringSession)
    }

    @MainActor
    func testRestoreSchedulingWaitsForStaleInitializationThenActivatesCurrentCredentialsOnce() async throws {
        let manager = RecoveryProfileManager()
        let oldStarted = expectation(description: "old initialization started")
        let newStarted = expectation(description: "current credentials activated")
        let (oldStream, releaseOld) = AsyncStream<Void>.makeStream()
        defer { releaseOld.finish() }
        let old = Task {
            await manager.initialize {
                oldStarted.fulfill()
                for await _ in oldStream {}
                return .restored(publicKey: "old-identity")
            }
        }
        await fulfillment(of: [oldStarted], timeout: 2)
        try await PubkyProfileManager.restoreSessionBackupState(
            nil,
            deleteKeychainValue: { _ in },
            removeOwnSharedRecords: {},
            forgetSessionAccess: {}
        )
        let (newStream, releaseNew) = AsyncStream<Void>.makeStream()
        defer { releaseNew.finish() }
        manager.scheduleInitializationAfterRestore {
            newStarted.fulfill()
            for await _ in newStream {}
            return .restored(publicKey: "new-identity")
        }
        XCTAssertNil(manager.currentSession)
        releaseOld.finish()
        await old.value
        await fulfillment(of: [newStarted], timeout: 2)
        let waiting = Task {
            await manager.initialize {
                XCTFail("Current activation must be shared")
                return .noSession
            }
        }
        await Task.yield()
        releaseNew.finish()
        await waiting.value
        XCTAssertEqual(manager.publicKey, "new-identity")
    }

    @MainActor
    func testRecoveryWaitsForStartupAndCoalescesConnectivityEvents() async {
        let manager = RecoveryProfileManager()
        let started = expectation(description: "startup started")
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let startup = Task {
            await manager.initialize {
                started.fulfill()
                for await _ in stream {}
                throw PubkyServiceError.authFailed("offline")
            }
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(manager.isRestoringSession)
        let restored = expectation(description: "one recovery")
        restored.assertForOverFulfill = true
        let retries = (0 ..< 2).map { _ in
            Task {
                await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                    restored.fulfill()
                    return .restored(publicKey: "existing-identity")
                }
            }
        }
        continuation.finish()
        await startup.value
        for retry in retries {
            await retry.value
        }
        await fulfillment(of: [restored], timeout: 2)
        XCTAssertFalse(manager.isRestoringSession)
        XCTAssertEqual(manager.publicKey, "existing-identity")
        XCTAssertEqual(manager.authState, .authenticated)
        XCTAssertNil(manager.initializationErrorMessage)
    }

    @MainActor
    func testOverlappingRecoverySharesFailureAndAllowsLaterRetry() async {
        let manager = RecoveryProfileManager()
        let started = expectation(description: "recovery started")
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let recovery = Task {
            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                started.fulfill()
                for await _ in stream {}
                throw PubkyServiceError.authFailed("offline")
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let waiting = expectation(description: "recovery callers waiting")
        waiting.expectedFulfillmentCount = 2
        let retries = (0 ..< 2).map { _ in
            Task {
                waiting.fulfill()
                await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                    XCTFail("Waiting callers must share the completed recovery attempt")
                    return .noSession
                }
            }
        }
        await fulfillment(of: [waiting], timeout: 2)
        continuation.finish()
        await recovery.value
        for retry in retries {
            await retry.value
        }
        XCTAssertNil(manager.publicKey)
        XCTAssertFalse(manager.isRestoringSession)

        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restored(publicKey: "existing-identity") }
        XCTAssertEqual(manager.publicKey, "existing-identity")
        XCTAssertEqual(manager.authState, .authenticated)
    }

    /// A tap on Try Again while Bitkit restores the session by itself, which found no proof that Ring took back its access.
    @MainActor
    func testATapAsksAlsoWhileAnAutomaticRestoreRuns() async {
        for isRestored in [false, true] {
            let manager = RecoveryProfileManager()
            let started = expectation(description: "recovery started")
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            let recovery = Task {
                await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                    started.fulfill()
                    for await _ in stream {}
                    return isRestored ? .restored(publicKey: "existing-identity") : .restorationFailed
                }
            }
            await fulfillment(of: [started], timeout: 2)
            let asked = expectation(description: "the tap asks")
            asked.isInverted = isRestored
            let tapped = expectation(description: "tapped")
            let tap = Task {
                tapped.fulfill()
                await manager.restoreSessionOnTap(hasStoredIdentity: { true }) {
                    asked.fulfill()
                    return .removedByRing(isNew: false)
                }
            }
            await fulfillment(of: [tapped], timeout: 2)
            continuation.finish()
            await recovery.value
            await tap.value

            await fulfillment(of: [asked], timeout: isRestored ? 0.1 : 2)
            XCTAssertEqual(manager.isRemovedByRing, !isRestored)
            XCTAssertEqual(manager.publicKey, isRestored ? "existing-identity" : nil)
        }
    }

    @MainActor
    func testAutomaticRecoveryKeepsUsableStateWhileRetryFails() async {
        let manager = RecoveryProfileManager()
        manager.isInitialized = true
        let started = expectation(description: "recovery started")
        let (retryStream, retryContinuation) = AsyncStream<Void>.makeStream()
        let recovery = Task {
            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                started.fulfill()
                for await _ in retryStream {}
                throw PubkyServiceError.authFailed("offline")
            }
        }

        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(manager.isRestoringSession)
        XCTAssertTrue(manager.isInitialized)
        XCTAssertNil(manager.initializationErrorMessage)
        XCTAssertFalse(manager.sessionRestorationFailed)

        retryContinuation.finish()
        await recovery.value
        XCTAssertFalse(manager.isRestoringSession)
        XCTAssertTrue(manager.isInitialized)
        XCTAssertNil(manager.initializationErrorMessage)
        XCTAssertFalse(manager.sessionRestorationFailed)
    }

    @MainActor
    func testTheSessionCheckEndsWithASessionChange() throws {
        let manager = PubkyProfileManager()
        XCTAssertNil(manager.sessionCheck(), "Signed out, there is no session to hand off")
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let check = try XCTUnwrap(manager.sessionCheck())
        XCTAssertTrue(check.isCurrent())
        XCTAssertTrue(manager.isCurrent(check.session))

        manager.publicKey = "pubky" + String(repeating: "z", count: 52)

        XCTAssertFalse(check.isCurrent(), "Another identity ends the check every screen was handed")
        XCTAssertFalse(manager.isCurrent(check.session))

        manager.publicKey = nil
        XCTAssertFalse(manager.isCurrent(nil), "No session is ever current, signed out or mid-change")
        XCTAssertTrue(manager.isUnchanged(since: nil), "Work started signed out still holds while signed out")
        XCTAssertFalse(manager.isUnchanged(since: check.session))
    }

    @MainActor
    func testAFailedSessionStartShowsTheAppsToastTextNotTheRawPubkyError() async {
        let manager = PubkyProfileManager()

        await manager.initialize { throw PubkyError.AuthFailed(reason: "raw sdk text") }

        XCTAssertEqual(manager.initializationErrorMessage, t("other__try_again"))
    }

    func testDisconnectOnlyForgetsAnIdentityThatNeverRestored() async throws {
        let calls = LockedCalls()

        try await PubkyProfileManager.signOutCleanup(
            isRestored: false,
            forgetSessionAccess: { calls.append("forget") },
            signOutRestored: { calls.append("signOut") }
        )
        try await PubkyProfileManager.signOutCleanup(
            isRestored: true,
            forgetSessionAccess: { calls.append("forget") },
            signOutRestored: { calls.append("signOut") }
        )

        XCTAssertEqual(calls.values, ["forget", "signOut"])
    }

    func testASignOutOrProfileDeletionRemovesTheV01EndpointsBeforeTheRevoke() async throws {
        let calls = LockedCalls()

        try await PubkyProfileManager.endRestoredSession(
            removeV01Endpoints: { calls.append("remove v0.1 endpoints") },
            revoke: { calls.append("revoke") }
        )

        XCTAssertEqual(calls.values, ["remove v0.1 endpoints", "revoke"], "The removal signs with the session the revoke ends")
    }

    @MainActor
    func testDisconnectOfAnIdentityThatNeverRestoredTakesItsPaymentMessagesAlong() async throws {
        await hideToasts()
        try await withEmptyIdentityStorage {
            let manager = RecoveryProfileManager()
            await manager.initialize { .restorationDeferred }
            XCTAssertEqual(manager.authState, .idle)
            PaykitAppOutcomeEffects.show(.paid)
            PaykitAppOutcomeEffects.show(.contactPaymentFailed)

            try await manager.signOutOrForget(allowDuringProfileDeletion: false, forgetSessionAccess: {}, signOutRestored: {})
        }
        let left = await hideToasts()
        XCTAssertEqual(left, [])
    }

    /// As at a first start offline, where only the saved key names the identity. Where its restore failed, none shows.
    @MainActor
    func testDisconnectOfAnIdentityThatNeverRestoredKeepsItsRemovalForTheNextSignIn() async throws {
        for hasFailed in [false, true] {
            try await assertItsRemovalIsKeptForTheNextSignIn(hasFailed: hasFailed)
        }
    }

    @MainActor
    private func assertItsRemovalIsKeptForTheNextSignIn(hasFailed: Bool) async throws {
        let defaults = try makeIsolatedDefaults()
        var tried: [String] = []
        PubkyProfileManager.askForV01Removal = { PaykitV01Endpoints.askForRemoval(identity: $0, defaults: defaults) }
        PubkyProfileManager.removeV01EndpointsOnce = { identity in
            if let owed = PaykitV01Endpoints.claimOwedRemoval(identity: identity, isPaykitAvailable: false, defaults: defaults) {
                tried.append(owed)
            }
        }
        try await withEmptyIdentityStorage {
            let secretKeyHex = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secretKeyHex.utf8))
            let manager = PubkyProfileManager(remoteProfileResolver: { _ in throw PubkyError.Transport(reason: "offline") })
            await manager.initialize { hasFailed ? .restorationFailed : .restorationDeferred }
            await manager.loadProfile()
            XCTAssertNil(manager.publicKey)
            XCTAssertEqual(manager.publicKeyForDisplay, hasFailed ? nil : publicKey)

            try await manager.signOutOrForget(allowDuringProfileDeletion: false, forgetSessionAccess: {}, signOutRestored: {})

            await RecoveryProfileManager().initialize { .restored(publicKey: "pubky" + String(repeating: "b", count: 52)) }
            XCTAssertEqual(tried, [], "Failed: \(hasFailed)")
            await RecoveryProfileManager().initialize { .restored(publicKey: publicKey) }
            XCTAssertEqual(tried, [publicKey], "Failed: \(hasFailed)")
        }
    }

    /// The user is signed out all the same.
    @MainActor
    func testASharedRecordThatASignOutCouldntRemoveGoesAtTheNextStart() async throws {
        let secretKeyHex = String(repeating: "01", count: 32)
        let pubky = try SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: secretKeyHex)
        let isGone = { SharedPubkyKeychain.isDefinitelyMissing(sourceApp: SharedPubkyKeychain.ownSourceApp, pubky: pubky) }
        defer { SharedPubkyKeychain.removeOwn(pubky: pubky) }
        try await withEmptyIdentityStorage {
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secretKeyHex.utf8))
            let manager = RecoveryProfileManager()
            await manager.initialize { .restorationDeferred }
            await eventually("it is published") {
                SharedPubkyKeychain.loadSecret(sourceApp: SharedPubkyKeychain.ownSourceApp, pubky: pubky) == secretKeyHex
            }

            // What clears the rest of the identity does nothing here, so the record stays.
            try await manager.signOut { try Keychain.delete(key: .pubkySecretKey) }
            XCTAssertFalse(isGone())

            await RecoveryProfileManager().initialize { .noSession }
            await eventually("nobody finds it any more") { isGone() }
        }
    }

    @MainActor
    func testDisconnectForgetsAProfileThatNeedsAnUpdate() async throws {
        try await withEmptyIdentityStorage {
            let manager = RecoveryProfileManager()
            let calls = LockedCalls()
            await manager.initialize { .restorationNeedsUpdate }
            XCTAssertTrue(manager.restorationNeedsUpdate)

            try await manager.signOutOrForget(
                allowDuringProfileDeletion: false,
                forgetSessionAccess: { calls.append("forget") },
                signOutRestored: { calls.append("signOut") }
            )

            XCTAssertEqual(calls.values, ["forget"])
            XCTAssertNil(manager.publicKeyForDisplay)
            XCTAssertFalse(manager.restorationNeedsUpdate)
        }
    }

    @MainActor
    func testDisconnectSignsOutAProfileRestoredWhileItWaits() async throws {
        try await withEmptyIdentityStorage {
            let manager = RecoveryProfileManager()
            let calls = LockedCalls()
            let started = expectation(description: "Restore started")
            let (resume, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            let restore = Task {
                await manager.initialize {
                    started.fulfill()
                    for await _ in resume {}
                    return .restored(publicKey: "restored-identity")
                }
            }
            await fulfillment(of: [started], timeout: 2)

            let disconnect = Task {
                try await manager.signOutOrForget(
                    allowDuringProfileDeletion: false,
                    forgetSessionAccess: { calls.append("forget") },
                    signOutRestored: { calls.append("signOut") }
                )
            }
            for _ in 0 ..< 5 {
                await Task.yield()
            }
            XCTAssertTrue(calls.values.isEmpty)
            continuation.finish()
            await restore.value
            try await disconnect.value

            XCTAssertEqual(calls.values, ["signOut"])
        }
    }

    @MainActor
    func testDisconnectEndsOnThisPhoneWhileTheServerAnswersNothing() async throws {
        try await withEmptyIdentityStorage {
            let savedStop = PubkyProfileManager.stopPaykitWallet
            defer { PubkyProfileManager.stopPaykitWallet = savedStop }
            let (resume, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            let waitForServer: @Sendable () async -> Void = { await Task.detached { for await _ in resume {} }.value }
            PubkyProfileManager.stopPaykitWallet = { _ in await waitForServer() }
            let manager = RecoveryProfileManager()
            let calls = LockedCalls()
            let started = expectation(description: "Restore started")
            let restore = Task {
                await manager.initialize {
                    started.fulfill()
                    await waitForServer()
                    return .restored(publicKey: "restored-identity")
                }
            }
            await fulfillment(of: [started], timeout: 2)
            let disconnected = expectation(description: "Disconnected while the server still answers nothing")

            let disconnect = Task {
                try await manager.signOutOrForget(
                    allowDuringProfileDeletion: false,
                    deadline: .now.advanced(by: .milliseconds(50)),
                    forgetSessionAccess: { calls.append("forget") },
                    signOutRestored: { calls.append("signOut") }
                )
                disconnected.fulfill()
            }
            await fulfillment(of: [disconnected], timeout: 5)
            continuation.finish()
            try await disconnect.value
            await restore.value

            XCTAssertEqual(calls.values, ["forget"])
            XCTAssertNil(manager.publicKey, "A restore the server answers later never brings the identity back")
        }
    }

    @MainActor
    func testRecoveryAsksForAnUpdateOnceAndStopsRetryingWhenPaykitStateIsNewer() async {
        let manager = RecoveryProfileManager()
        manager.isInitialized = true

        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationNeedsUpdate }
        XCTAssertTrue(manager.sessionRestorationNeedsUpdate)
        XCTAssertFalse(manager.sessionRestorationFailed)

        manager.sessionRestorationNeedsUpdate = false
        let attempts = SessionRecoveryAttempts()
        await manager.retrySessionRestoration(sleep: { _ in XCTFail("Retried after newer Paykit state") }, hasStoredIdentity: { true }) {
            _ = await attempts.next()
            return .restorationNeedsUpdate
        }
        let attemptCount = await attempts.next() - 1
        XCTAssertEqual(attemptCount, 1)
        XCTAssertFalse(manager.sessionRestorationNeedsUpdate)
        XCTAssertTrue(manager.restorationNeedsUpdate)

        manager.sessionRestorationNeedsUpdate = true
        manager.clearAuthenticatedStateForTesting()
        XCTAssertFalse(manager.restorationNeedsUpdate)
        XCTAssertFalse(manager.sessionRestorationNeedsUpdate)
    }

    @MainActor
    func testAutomaticRecoveryDoesNotRepeatFailureNotificationAndClearsStaleErrorOnSuccess() async {
        let manager = RecoveryProfileManager()
        manager.isInitialized = true

        for _ in 0 ..< 2 {
            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationFailed }
            XCTAssertTrue(manager.isInitialized)
            XCTAssertNil(manager.initializationErrorMessage)
            XCTAssertFalse(manager.sessionRestorationFailed)
        }

        manager.isInitialized = false
        manager.initializationErrorMessage = "offline"
        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restored(publicKey: "existing-identity") }
        XCTAssertTrue(manager.isInitialized)
        XCTAssertNil(manager.initializationErrorMessage)
        XCTAssertEqual(manager.publicKey, "existing-identity")
    }

    @MainActor
    func testRecoverySkipsMissingAndUnreadableIdentities() async {
        let manager = RecoveryProfileManager()
        await manager.restoreSessionIfNeeded(hasStoredIdentity: { false }) {
            XCTFail("No saved identity to restore")
            return .noSession
        }
        await manager.restoreSessionIfNeeded(hasStoredIdentity: { throw PubkyServiceError.authFailed("keychain unavailable") }) {
            XCTFail("Unreadable credentials must not be interpreted as an absent identity")
            return .noSession
        }
        XCTAssertNil(manager.publicKey)
    }

    @MainActor
    func testBackupReplacementSuppressesRecoveryAndDiscardsLateResult() async throws {
        let manager = RecoveryProfileManager()
        let started = expectation(description: "recovery started")
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let recovery = Task {
            await manager.initialize {
                started.fulfill()
                for await _ in stream {}
                return .restored(publicKey: "old-identity")
            }
        }
        await fulfillment(of: [started], timeout: 2)
        try await PubkyProfileManager.restoreSessionBackupState(
            nil,
            deleteKeychainValue: { _ in },
            removeOwnSharedRecords: {},
            forgetSessionAccess: {
                continuation.finish()
                await recovery.value
                await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                    XCTFail("Recovery must not run while replacing credentials")
                    return .restored(publicKey: "old-identity")
                }
            }
        )
        XCTAssertNil(manager.publicKey)
        XCTAssertEqual(manager.authState, .idle)
    }

    @MainActor
    func testIdentityRestorationPreservesCredentialsForRetry() async throws {
        for failedStep in ["load", "signIn", "profile"] {
            for failure in [PubkyServiceError.authFailed("offline") as Error, CancellationError()] {
                var storedKey: String? = "existing-key"
                var shouldFail = true
                var profilePublicKey: String?

                func complete() async throws {
                    try await PubkyProfileManager.completeIdentityCreation(
                        loadStoredSecretKey: {
                            if shouldFail, failedStep == "load" {
                                throw failure
                            }
                            return storedKey
                        },
                        signIn: {
                            XCTAssertEqual($0, "existing-key")
                            if shouldFail, failedStep == "signIn" {
                                throw failure
                            }
                            return "pubky_existing"
                        },
                        signUp: {
                            XCTFail("An existing identity must not be registered on another homeserver")
                            return "pubky_new"
                        },
                        createProfile: {
                            if shouldFail, failedStep == "profile" {
                                throw failure
                            }
                            profilePublicKey = $0
                        },
                        discardSessionAccess: {
                            storedKey = nil
                            XCTFail("Recovery must preserve the existing identity")
                        }
                    )
                }

                do {
                    try await complete()
                    XCTFail("Expected recovery to fail")
                } catch {
                    XCTAssertEqual(error is CancellationError, failure is CancellationError)
                    XCTAssertEqual(error.localizedDescription, failure.localizedDescription)
                }
                XCTAssertNil(profilePublicKey)
                XCTAssertEqual(storedKey, "existing-key")

                shouldFail = false
                try await complete()
                XCTAssertEqual(profilePublicKey, "pubky_existing")
                XCTAssertEqual(storedKey, "existing-key")
            }
        }
    }

    @MainActor
    func testIdentityCreationWithoutLocalKeyKeepsSignupAndCleanup() async throws {
        for storedKey in [nil, ""] as [String?] {
            for failsToSaveProfile in [false, true] {
                var didSignUp = false
                var didDiscard = false
                var profilePublicKey: String?

                do {
                    try await PubkyProfileManager.completeIdentityCreation(
                        loadStoredSecretKey: { storedKey },
                        signIn: { _ in
                            XCTFail("No local identity exists to restore")
                            return "pubky_existing"
                        },
                        signUp: {
                            didSignUp = true
                            return "pubky_new"
                        },
                        createProfile: {
                            if failsToSaveProfile {
                                throw PubkyServiceError.authFailed("profile")
                            }
                            profilePublicKey = $0
                        },
                        discardSessionAccess: { didDiscard = true }
                    )
                    XCTAssertFalse(failsToSaveProfile)
                } catch {
                    XCTAssertTrue(failsToSaveProfile)
                }

                XCTAssertTrue(didSignUp)
                XCTAssertEqual(didDiscard, failsToSaveProfile)
                XCTAssertEqual(profilePublicKey, failsToSaveProfile ? nil : "pubky_new")
            }
        }
    }

    @MainActor
    func testCreateIdentityHoldsTheSetupPendingUntilItsProfileIsStored() async {
        let defaults = UserDefaults.standard
        let previousPending = defaults.object(forKey: "pubky_profile_setup_pending")
        defer { defaults.set(previousPending, forKey: "pubky_profile_setup_pending") }

        // Also with one an earlier setup left.
        for wasPending in [false, true] {
            defaults.set(wasPending, forKey: "pubky_profile_setup_pending")
            let manager = KeyDerivationProbeProfileManager()
            var isHeld = false
            do {
                try await manager.createIdentity(name: "Test", bio: "", links: [], loadStoredSecretKey: {
                    isHeld = PubkyProfileManager.isStoredProfileSetupPending
                    return nil
                })
                XCTFail("Expected key derivation probe to stop creation")
            } catch {
                XCTAssertTrue(manager.didDeriveKeys)
                XCTAssertTrue(isHeld, "A wallet that opens meanwhile shares no endpoints")
                XCTAssertFalse(manager.isProfileSetupPending)
            }
        }
    }

    /// The sign-out comes and ends once the key is read, the stored one or a new one.
    @MainActor
    func testCreateIdentityEndsWithASignOutThatRanSinceItsKeyWasRead() async throws {
        let signOut: () async -> Void = {
            await PubkySessionService.shared.beginProfileTeardown()
            await PubkySessionService.shared.endProfileTeardown()
        }
        for storedKey in ["key", nil] {
            try await withRestoredProfileDefaults {
                let publications = ProfilePublications()
                let manager = KeyDerivationProbeProfileManager(profilePublisher: { try await publications.publish($0, expectedIdentity: $1) })
                manager.deriveKeysOperation = {
                    await signOut()
                    return (ringKeyA, "key")
                }

                do {
                    try await manager.createIdentity(
                        name: "Alice", bio: "", links: [],
                        loadStoredSecretKey: {
                            if storedKey != nil {
                                await signOut()
                            }
                            return storedKey
                        },
                        // As the session service, before it asks the homeserver.
                        signIn: { _, epoch in
                            _ = try await PubkySessionService.shared.admit(epoch)
                            return ringKeyA
                        },
                        signUp: { _, epoch in _ = try await PubkySessionService.shared.admit(epoch) }
                    )
                    XCTFail("The sign-out ended it")
                } catch PubkyServiceError.identityChanged {}

                XCTAssertEqual(manager.didDeriveKeys, storedKey == nil)
                XCTAssertNil(manager.publicKey)
                XCTAssertFalse(manager.isProfileSetupPending)
                let published = await publications.published
                XCTAssertTrue(published.isEmpty)
            }
        }
    }

    /// Each comes while the profile is on its way to the homeserver, which takes it or not. What it left stays as it is.
    @MainActor
    func testCreateIdentityLeavesAloneWhatASignOutAWipeOrAnotherSignInLeft() async throws {
        let (publish, allowsWalletWork) = (PubkyProfileManager.publishPublicEndpoints, PubkyProfileManager.allowsWalletWork)
        defer { (PubkyProfileManager.publishPublicEndpoints, PubkyProfileManager.allowsWalletWork) = (publish, allowsWalletWork) }
        let events = TeardownEvents()
        PubkyProfileManager.publishPublicEndpoints = { events.record("publish") }
        PubkyProfileManager.stopPaykitWallet = { _ in events.record("teardown") }
        let pendingKey = "pubky_profile_setup_pending"

        for overtakenBy in ["a sign-out", "a wipe", "a wipe under way", "another sign-in"] {
            for start in ["signed in", "sign-in", "sign-up"] {
                for isStored in [true, false] {
                    let name = "\(start), \(overtakenBy), stored: \(isStored)"
                    try await withEmptyIdentityStorage {
                        PubkyProfileManager.allowsWalletWork = { true }
                        let publications = ProfilePublications()
                        await publications.hold()
                        let manager = KeyDerivationProbeProfileManager(
                            profilePublisher: { try await publications.publish($0, expectedIdentity: $1) }
                        )
                        manager.deriveKeysOperation = { (ringKeyA, "key") }
                        manager.publicKey = start == "signed in" ? ringKeyA : nil
                        let creation = Task {
                            try await manager.createIdentity(
                                name: "Alice", bio: "", links: [], loadStoredSecretKey: { start == "sign-in" ? "key" : nil },
                                signIn: { _, _ in ringKeyA }, signUp: { _, _ in }
                            )
                        }
                        await publications.waitUntilHeld(1)

                        switch overtakenBy {
                        case "a wipe":
                            await PubkyProfileManager.clearLocalState(
                                forgetSessionAccess: {}, clearAppState: { UserDefaults.standard.removeObject(forKey: pendingKey) }
                            )
                        case "a wipe under way":
                            PubkyProfileManager.allowsWalletWork = { false }
                        default:
                            try await manager.signOut(performSessionCleanup: {})
                        }
                        if overtakenBy == "another sign-in" {
                            try await signUp(manager, as: ringKeyB)
                        }
                        let left = (manager.publicKey, manager.isProfileSetupPending, UserDefaults.standard.object(forKey: pendingKey) as? Bool)
                        _ = events.take()

                        await publications.release(failing: !isStored)
                        let result = await creation.result

                        XCTAssertThrowsError(try result.get(), name) { error in
                            XCTAssertEqual(error is CancellationError, isStored, "\(name): \(error)")
                        }
                        XCTAssertEqual(manager.publicKey, left.0, name)
                        XCTAssertEqual(manager.isProfileSetupPending, left.1, name)
                        XCTAssertEqual(UserDefaults.standard.object(forKey: pendingKey) as? Bool, left.2, name)
                        XCTAssertNil(manager.profile, name)
                        XCTAssertNil(UserDefaults.standard.string(forKey: "pubky_profile_name"), name)
                        XCTAssertEqual(events.take(), [], name)
                    }
                }
            }
        }
    }

    /// Completes a sign-up through a link.
    @MainActor
    private func signUp(_ manager: PubkyProfileManager, as publicKey: String, activate: () async throws -> Void = {}) async throws {
        try await manager.completeSignupAuthenticationForTesting(
            publicKey: publicKey,
            registerIdentity: {
                PubkyRegisteredIdentity(
                    session: PubkyGrantSession(sessionSecret: "session", publicKey: publicKey, clientId: "", capabilities: ""),
                    secretKeyHex: "key", teardownEpoch: 0
                )
            },
            approveAuth: {},
            activateIdentity: { _ in try await activate() }
        )
    }

    @MainActor
    func testCreateIdentityForAPubkyThatIsNotSignedInAnyMoreWritesNothing() async throws {
        for signedIn in [nil, ringKeyB] {
            try await withEmptyIdentityStorage {
                let publications = ProfilePublications()
                let manager = KeyDerivationProbeProfileManager(profilePublisher: { try await publications.publish($0, expectedIdentity: $1) })
                manager.deriveKeysOperation = { (ringKeyB, "key") }
                manager.publicKey = signedIn

                do {
                    try await manager.createIdentity(
                        name: "Alice", bio: "", links: [], onlyFor: ringKeyA,
                        loadStoredSecretKey: { nil }, signUp: { _, _ in XCTFail("Nobody signs up") }
                    )
                    XCTFail("Expected the creation to be refused")
                } catch PubkyServiceError.identityChanged {}

                XCTAssertEqual(manager.publicKey, signedIn)
                XCTAssertFalse(manager.didDeriveKeys)
                XCTAssertFalse(manager.isProfileSetupPending)
                let published = await publications.published
                XCTAssertTrue(published.isEmpty)
            }
        }
    }

    /// A page opened with nobody signed in is for the wallet's own pubky: its creation may sign that one in. No key of another
    /// one is signed in or up with, and the setup stays as it was.
    @MainActor
    func testCreateIdentityFromASignedOutPageStaysWithThePagesPubky() async throws {
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer { PubkyProfileManager.publishPublicEndpoints = publish }
        PubkyProfileManager.publishPublicEndpoints = {}
        let cases: [(name: String, signedIn: String?, storedKeyOf: String?, isCreated: Bool)] = [
            ("another one signed in meanwhile", ringKeyB, ringKeyB, false),
            ("the stored key is another one's", nil, ringKeyB, false),
            ("no key is stored, and the derived one is another one's", nil, nil, false),
            ("nobody is signed in", nil, ringKeyA, true),
            ("taken up again after its sign-in", ringKeyA, ringKeyA, true),
        ]

        for testCase in cases {
            try await withEmptyIdentityStorage {
                UserDefaults.standard.removeObject(forKey: "pubky_profile_setup_pending")
                let publications = ProfilePublications()
                let manager = KeyDerivationProbeProfileManager(profilePublisher: { try await publications.publish($0, expectedIdentity: $1) })
                manager.publicKey = testCase.signedIn
                manager.deriveKeysOperation = { (ringKeyB, "key") }
                var signIns = 0
                func create() async throws {
                    try await manager.createIdentity(
                        name: "Alice", bio: "", links: [], onlyFor: ringKeyA, maySignIn: true,
                        loadStoredSecretKey: { testCase.storedKeyOf == nil ? nil : "key" },
                        publicKeyOfSecretKey: { _ in testCase.storedKeyOf ?? ringKeyB },
                        signIn: { _, _ in
                            signIns += 1
                            return testCase.storedKeyOf ?? ringKeyB
                        },
                        signUp: { _, _ in XCTFail("Signed up: \(testCase.name)") }
                    )
                }

                if testCase.isCreated {
                    try await create()
                } else {
                    do {
                        try await create()
                        XCTFail("Expected the creation to be refused: \(testCase.name)")
                    } catch PubkyServiceError.identityChanged {}
                }

                XCTAssertEqual(signIns, testCase.isCreated && testCase.signedIn == nil ? 1 : 0, testCase.name)
                XCTAssertEqual(manager.publicKey, testCase.isCreated ? ringKeyA : testCase.signedIn, testCase.name)
                XCTAssertFalse(manager.isProfileSetupPending, testCase.name)
                let published = await publications.published
                XCTAssertEqual(published.count, testCase.isCreated ? 1 : 0, testCase.name)
            }
        }
    }

    /// Nobody else came, so the session goes with the profile that wasn't stored.
    @MainActor
    func testCreateIdentityEndsTheSessionOfASignUpWithoutAProfile() async throws {
        try await withEmptyIdentityStorage {
            let events = TeardownEvents()
            PubkyProfileManager.stopPaykitWallet = { _ in events.record("teardown") }
            let manager = KeyDerivationProbeProfileManager(profilePublisher: { _, _ in throw ProfilePublicationError() })
            manager.deriveKeysOperation = { (ringKeyA, "key") }

            await XCTAssertThrowsErrorAsync {
                try await manager.createIdentity(name: "Alice", bio: "", links: [], loadStoredSecretKey: { nil }, signUp: { _, _ in })
            }

            XCTAssertEqual(events.take(), ["teardown"])
            XCTAssertNil(manager.publicKey)
            XCTAssertFalse(manager.isProfileSetupPending)
        }
    }

    @MainActor
    func testCreateIdentityReadsNoKeyDuringAWipe() async throws {
        let allowsWalletWork = PubkyProfileManager.allowsWalletWork
        defer { PubkyProfileManager.allowsWalletWork = allowsWalletWork }
        PubkyProfileManager.allowsWalletWork = { false }
        try await withRestoredProfileDefaults {
            UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
            let manager = PubkyProfileManager()
            do {
                try await manager.createIdentity(name: "Alice", bio: "", links: [], loadStoredSecretKey: {
                    XCTFail("The wipe comes first")
                    return "key"
                }, signIn: { _, _ in ringKeyA })
                XCTFail("The wipe ended it")
            } catch is CancellationError {}
            XCTAssertFalse(manager.isProfileSetupPending)
        }
    }

    /// The wallet opens once the sign-in is done, so its public endpoints go on waiting for the profile.
    @MainActor
    func testCreateIdentityLeavesTheSetupPendingWhenOnlyTheProfileIsNotStored() async throws {
        try await withRestoredProfileDefaults {
            let publish = PubkyProfileManager.publishPublicEndpoints
            defer { PubkyProfileManager.publishPublicEndpoints = publish }
            var endpointsPublished = 0
            PubkyProfileManager.publishPublicEndpoints = { endpointsPublished += 1 }
            UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
            let publications = ProfilePublications()
            let manager = PubkyProfileManager(profilePublisher: { try await publications.publish($0, expectedIdentity: $1) })
            func create(signIn: @escaping (String, Int) async throws -> String) async throws {
                try await manager.createIdentity(name: "Alice", bio: "", links: [], loadStoredSecretKey: { "key" }, signIn: signIn)
            }

            await XCTAssertThrowsErrorAsync { try await create { _, _ in throw PubkyServiceError.authFailed("sign-in") } }
            XCTAssertFalse(manager.isProfileSetupPending, "Nobody is signed in")

            await publications.hold()
            let failing = Task { try await create { _, _ in ringKeyA } }
            await publications.waitUntilHeld(1)
            await publications.release(failing: true)
            let failed = await failing.result
            XCTAssertThrowsError(try failed.get())
            XCTAssertTrue(manager.isProfileSetupPending)
            XCTAssertTrue(PubkyProfileManager.isStoredProfileSetupPending)
            XCTAssertEqual(endpointsPublished, 0)

            try await create { _, _ in ringKeyA }
            XCTAssertFalse(manager.isProfileSetupPending)
            XCTAssertEqual(endpointsPublished, 1)
        }
    }

    /// pubky.app takes a picture only for a profile that is there. One that fails leaves the new profile without a picture.
    @MainActor
    func testANewProfileIsStoredBeforeItsPicture() async throws {
        enum Failure { case upload, save }
        let cases = [[], ["friend"]].flatMap { tags in [nil, Failure.upload, .save].map { (tags: tags, failure: $0) } }
        for (tags, failure) in cases {
            let name = "\(failure.map { "\($0) fails" } ?? "nothing fails"), tags: \(tags)"
            try await withPictureProfile { io, publish, makeManager in
                let manager = makeManager { data, identity in
                    if failure == .save, data.image != nil {
                        throw ProfilePublicationError()
                    }
                    try await publish(data, identity)
                } _: { _, identity in
                    XCTAssertEqual(identity, ringKeyA, name)
                    // With tags the first copy comes before the picture.
                    let earlier = await io.copyWrites
                    XCTAssertEqual(earlier.map(\.tags), tags.isEmpty ? [] : [tags], name)
                    if failure == .upload {
                        throw AvatarUploadError()
                    }
                }
                var endpointsPublished = 0
                PubkyProfileManager.publishPublicEndpoints = { endpointsPublished += 1 }

                try await manager.createIdentity(
                    name: "Alice", bio: "", links: [], tags: tags, avatarImage: makeAvatarImage(),
                    loadStoredSecretKey: { "key" }, signIn: { _, _ in ringKeyA }
                )

                let published = await io.published
                XCTAssertEqual(published.map(\.revision), failure == nil ? [nil, "r1"] : [nil], name)
                XCTAssertEqual(published.map(\.update.image), failure == nil ? [nil, uploadedAvatarUri] : [nil], name)
                // Without tags one copy, with the picture, or without it in the background.
                var images: [String?] = tags.isEmpty ? [] : [nil]
                if failure == nil {
                    images.append(uploadedAvatarUri)
                } else if tags.isEmpty {
                    images.append(nil)
                }
                for _ in 0 ..< 200 where await io.copyWrites.count < images.count {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let copies = await io.copyWrites
                XCTAssertEqual(copies.map(\.image), images, name)
                XCTAssertEqual(manager.profile?.name, "Alice", name)
                XCTAssertEqual(manager.profile?.tags, tags, name)
                XCTAssertEqual(manager.profile?.imageUrl, failure == nil ? uploadedAvatarUri : nil, name)
                XCTAssertEqual(manager.profile?.revision, failure == nil ? "r2" : "r1", name)
                XCTAssertTrue(manager.isAuthenticated, name)
                XCTAssertFalse(manager.isProfileSetupPending, name)
                XCTAssertEqual(endpointsPublished, 1, name)
            }
        }
    }

    @MainActor
    func testTheTagsAFormCouldNotShowStayWithTheNewPicture() async throws {
        let copy = PubkyProfileData(name: "Alice", bio: "", image: nil, links: [], tags: ["friend"])
        try await withPictureProfile(copy: copy) { io, publish, makeManager in
            let manager = makeManager(publish) { _, _ in }

            try await manager.createIdentity(
                name: "Alice", bio: "", links: [], tags: ["vip"], baseTagsUnread: true, avatarImage: makeAvatarImage(),
                loadStoredSecretKey: { "key" }, signIn: { _, _ in ringKeyA }
            )

            let copies = await io.copyWrites
            XCTAssertEqual(copies.map(\.tags), [["friend", "vip"], ["friend", "vip"]])
            XCTAssertEqual(manager.profile?.tags, ["friend", "vip"])
        }
    }

    /// The picture can take long enough for another device to have saved tags.
    @MainActor
    func testTagsAddedElsewhereStayWhileANewProfilesPictureFollows() async throws {
        let newer = PubkyProfileData(name: "Alice", bio: "", image: nil, links: [], tags: ["friend"])
        for uploadFails in [false, true] {
            try await withPictureProfile { io, publish, makeManager in
                let manager = makeManager(publish) { _, _ in
                    await io.changeCopyElsewhere(to: newer)
                    if uploadFails {
                        throw AvatarUploadError()
                    }
                }

                try await manager.createIdentity(
                    name: "Alice", bio: "", links: [], avatarImage: makeAvatarImage(),
                    loadStoredSecretKey: { "key" }, signIn: { _, _ in ringKeyA }
                )
                if uploadFails {
                    // An edit before the next load
                    let profile = try XCTUnwrap(manager.profile)
                    _ = try await manager.saveProfile(
                        name: "Alicia", bio: "", links: [], tags: profile.tags, baseRevision: profile.revision,
                        baseTagsUnread: profile.tagsUnread
                    )
                }

                let copies = await io.copyWrites
                XCTAssertEqual(copies.map(\.tags), [["friend"]], "upload fails: \(uploadFails)")
                XCTAssertEqual(manager.profile?.tags, ["friend"], "upload fails: \(uploadFails)")
            }
        }
    }

    @MainActor
    func testAProfileThatIsThereIsWrittenOnceWithItsNewPicture() async throws {
        let stored = PubkyProfileSnapshot(
            publicKey: ringKeyA, profile: .init(name: "Alice", bio: nil, image: nil, links: [], status: nil), revision: "r0", fetchedAt: ""
        )
        for uploadFails in [true, false] {
            try await withPictureProfile(stored: stored) { io, publish, makeManager in
                let manager = makeManager(publish) { _, _ in
                    if uploadFails {
                        throw AvatarUploadError()
                    }
                }
                func create() async throws {
                    try await manager.createIdentity(
                        name: "Alice", bio: "", links: [], baseRevision: "r0", avatarImage: makeAvatarImage(),
                        loadStoredSecretKey: { "key" }, signIn: { _, _ in ringKeyA }
                    )
                }

                if uploadFails {
                    await XCTAssertThrowsErrorAsync { try await create() }
                } else {
                    try await create()
                }

                let published = await io.published
                XCTAssertEqual(published.map(\.revision), uploadFails ? [] : ["r0"])
                XCTAssertEqual(published.map(\.update.image), uploadFails ? [] : [uploadedAvatarUri])
                XCTAssertEqual(manager.isProfileSetupPending, uploadFails)
            }
        }
    }

    @MainActor
    func testALatePictureChangesNothingAfterASignOut() async throws {
        try await withPictureProfile { _, publish, makeManager in
            let uploads = AvatarUploads()
            await uploads.hold()
            let manager = makeManager(publish) { _ = try await uploads.upload($0, expectedIdentity: $1) }
            let avatar = makeAvatarImage()
            let creation = Task {
                try await manager.createIdentity(
                    name: "Alice", bio: "", links: [], avatarImage: avatar, loadStoredSecretKey: { "key" }, signIn: { _, _ in ringKeyA }
                )
            }
            await uploads.waitUntilHeld(1)
            XCTAssertEqual(manager.profile?.name, "Alice", "Stored already")

            try await manager.signOut(performSessionCleanup: {})
            await uploads.release()
            try await creation.value

            XCTAssertNil(manager.publicKey)
            XCTAssertNil(manager.profile)
            XCTAssertFalse(manager.isProfileSetupPending)
        }
    }

    /// A profile that is still only in Bitkit's own copy has none on pubky.app yet. A failed picture is told there, as the user
    /// is on the form, whose next save goes on from the profile now stored.
    @MainActor
    func testAnEditOfAProfileNotYetOnPubkyAppStoresItBeforeItsPicture() async throws {
        for uploadFails in [true, false] {
            try await withPictureProfile { io, publish, makeManager in
                let manager = makeManager(publish) { _, _ in
                    if uploadFails {
                        throw AvatarUploadError()
                    }
                }
                manager.publicKey = ringKeyA
                func edit() async throws -> Bool {
                    try await manager.saveProfile(name: "Alice", bio: "new bio", links: [], tags: ["friend"], avatarImage: makeAvatarImage())
                }

                if uploadFails {
                    await XCTAssertThrowsErrorAsync { try await edit() }
                } else {
                    let isSaved = try await edit()
                    XCTAssertTrue(isSaved)
                }

                let published = await io.published
                XCTAssertEqual(published.map(\.revision), uploadFails ? [nil] : [nil, "r1"])
                XCTAssertEqual(published.map(\.update.image), uploadFails ? [nil] : [nil, uploadedAvatarUri])
                XCTAssertEqual(manager.profile?.revision, uploadFails ? "r1" : "r2")
                XCTAssertEqual(manager.profile?.bio, "new bio")
                XCTAssertEqual(manager.profile?.tags, ["friend"])
                XCTAssertEqual(manager.profile?.imageUrl, uploadFails ? nil : uploadedAvatarUri)
            }
        }
    }

    /// The profile is stored with its tags before the picture, so a later save compares its tags with those.
    @MainActor
    func testTagsStoredBeforeThePictureAreNotReportedAsUnsaved() async throws {
        try await withPictureProfile { io, publish, makeManager in
            // The picture goes up, and the copy can't be written with it.
            let manager = makeManager(publish) { _, _ in await io.failNextCopyWrite(URLError(.notConnectedToInternet)) }
            manager.publicKey = ringKeyA

            let isSaved = try await manager.saveProfile(
                name: "Alice", bio: "", links: [], tags: ["friend"], avatarImage: makeAvatarImage(), baseTags: []
            )

            XCTAssertTrue(isSaved)
            XCTAssertEqual(manager.profile?.tags, ["friend"])
            let copy = try await io.currentCopy()
            XCTAssertEqual(copy?.tags, ["friend"])
            let published = await io.published
            XCTAssertNotNil(published.last?.update.image)
        }
    }

    /// The form takes "work" out of a profile that was only in Bitkit's own copy, and its picture fails. Once another phone
    /// has put "work" back, trying the picture again keeps it, unless the first save couldn't tell whether it was out.
    @MainActor
    func testTryingAPictureAgainChangesOnlyTagsThatWerentStoredBeforeIt() async throws {
        for isAnswerLost in [false, true] {
            let copy = PubkyProfileData(name: "Alice", bio: "", image: nil, links: [], tags: ["friend", "work"])
            try await withPictureProfile(copy: copy) { io, publish, makeManager in
                let failedUploads = TeardownEvents()
                let manager = makeManager(publish) { _, _ in
                    if failedUploads.take().isEmpty {
                        failedUploads.record("upload")
                        throw AvatarUploadError()
                    }
                }
                manager.publicKey = ringKeyA
                if isAnswerLost {
                    await io.loseNextCopyAnswer(URLError(.networkConnectionLost))
                }
                var revision: String?
                var baseTags: [String]? = ["friend", "work"]
                var triedTags: Set<String> = []
                func save() async throws -> Bool {
                    try await manager.saveProfile(
                        name: "Alice", bio: "", links: [], tags: ["friend"], avatarImage: makeAvatarImage(),
                        baseRevision: revision, baseTags: baseTags, triedTags: triedTags
                    ) { stored, storedTags, unsureTags in
                        (revision, baseTags, triedTags) = (stored.revision, storedTags, unsureTags)
                    }
                }

                await XCTAssertThrowsErrorAsync { _ = try await save() }
                XCTAssertEqual(revision, "r1")
                XCTAssertEqual(baseTags, isAnswerLost ? ["friend", "work"] : ["friend"])
                XCTAssertEqual(triedTags, isAnswerLost ? ["work"] : [])
                let first = try await io.currentCopy()
                XCTAssertEqual(first?.tags, ["friend"])

                await io.changeCopyElsewhere(to: copy)
                let isSaved = try await save()

                XCTAssertTrue(isSaved)
                let saved = try await io.currentCopy()
                XCTAssertEqual(saved?.tags, isAnswerLost ? ["friend"] : ["friend", "work"])
                XCTAssertEqual(manager.profile?.tags, saved?.tags)
                XCTAssertEqual(manager.profile?.imageUrl, uploadedAvatarUri)
            }
        }
    }

    /// Runs `body` with a homeserver that holds `stored` for `ringKeyA`, the store's save to it, and what makes a manager whose
    /// uploads the homeserver refuses without a profile, as pubky.app's are.
    @MainActor
    private func withPictureProfile(
        stored: PubkyProfileSnapshot? = nil,
        copy: PubkyProfileData? = nil,
        _ body: (
            _ io: ProfileIOStub,
            _ publish: @escaping PubkyProfileManager.ProfilePublisher,
            _ makeManager: (
                _ publisher: @escaping PubkyProfileManager.ProfilePublisher,
                _ upload: @escaping @Sendable (Data, String?) async throws -> Void
            ) -> PubkyProfileManager
        ) async throws -> Void
    ) async throws {
        snapshotAppDefaults(PubkyAppProfileStore.pubkyAppProfileOwnersKey, PubkyAppProfileStore.pubkyAppAvatarPendingKey)
        try await withRestoredProfileDefaults {
            let publishEndpoints = PubkyProfileManager.publishPublicEndpoints
            defer { PubkyProfileManager.publishPublicEndpoints = publishEndpoints }
            PubkyProfileManager.publishPublicEndpoints = {}
            UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
            let io = ProfileIOStub(copy: .success(copy), pubkyProfile: stored)
            let profileIO = io.profileIO(signedIn: ringKeyA)
            let store = PubkyAppProfileStore(profileIO: profileIO)
            if stored != nil {
                _ = try await store.load(publicKey: ringKeyA)
            }
            try await withStoredSessionSecret {
                try await body(io, { try await store.save($0, expectedIdentity: $1) }) { publisher, upload in
                    PubkyProfileManager(
                        profilePublisher: publisher,
                        savedProfile: { await store.savedProfile(saveId: $0) },
                        avatarUploader: { data, identity in
                            guard try await profileIO.fetchPubkyProfile(ringKeyA) != nil else {
                                throw PubkyError.InvalidInput(reason: "publish the Pubky app profile before its avatar")
                            }
                            try await upload(data, identity)
                            return uploadedAvatarUri
                        },
                        heldCopyWriter: { await store.writeHeldCopy(publicKey: $0) }
                    )
                }
            }
        }
    }

    @MainActor
    func testCreateIdentityPreservesUnreadTagsFromTheRestoreFormAfterRefresh() async throws {
        try await withRestoredProfileDefaults {
            UserDefaults.standard.set(true, forKey: "pubky_profile_setup_pending")
            var unread = makeProfile(publicKey: ringKeyA, name: "Alice")
            unread.revision = "restored-revision"
            unread.tagsUnread = true
            let stub = RemoteProfileStub(profiles: [ringKeyA: unread])
            let publications = ProfilePublications()
            let manager = PubkyProfileManager(
                remoteProfileResolver: { try await stub.resolve($0) },
                profilePublisher: { try await publications.publish($0, expectedIdentity: $1) }
            )
            manager.publicKey = ringKeyA
            await manager.loadProfile()
            let restored = try XCTUnwrap(manager.profile)
            XCTAssertTrue(restored.tagsUnread)
            XCTAssertTrue(restored.tags.isEmpty)

            let refreshed = unread.withTags(["friend", "work"])
            var readable = refreshed
            readable.tagsUnread = false
            await stub.setProfile(readable, for: ringKeyA)
            await manager.loadProfile()
            XCTAssertEqual(manager.profile?.tags, ["friend", "work"])
            XCTAssertEqual(manager.profile?.tagsUnread, false)

            let v01Removals = TeardownEvents()
            PubkyProfileManager.removeV01EndpointsOnce = { v01Removals.record($0) }
            try await manager.createIdentity(
                name: "Renamed",
                bio: restored.bio,
                links: restored.links,
                tags: restored.tags,
                baseRevision: restored.revision,
                baseTagsUnread: restored.tagsUnread
            )

            XCTAssertEqual(v01Removals.take(), [ringKeyA], "A removal still owed for the identity runs")
            let published = await publications.published
            let profile = try XCTUnwrap(published.first)
            XCTAssertEqual(published.count, 1)
            XCTAssertEqual(profile.baseRevision, "restored-revision")
            XCTAssertTrue(profile.baseTagsUnread, "The store must preserve the tags the restore form could not show")
        }
    }

    @MainActor
    func testSignupDoesNotRestoreProfileStateAfterWalletReset() async throws {
        snapshotAppDefaultsDomain()
        let keys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]
        let saved = try keys.map { try Keychain.load(key: $0) }
        defer {
            for (key, data) in zip(keys, saved) {
                if let data {
                    try? Keychain.upsert(key: key, data: data)
                } else {
                    try? Keychain.delete(key: key)
                }
            }
        }
        for key in keys {
            try Keychain.delete(key: key)
        }
        for resetStep in ["register", "authorize", "activate"] {
            let manager = PubkyProfileManager()
            let session = PubkyRegisteredIdentity(
                session: PubkyGrantSession(sessionSecret: "session", publicKey: "pubky_test", clientId: "", capabilities: ""),
                secretKeyHex: "secret-key",
                teardownEpoch: 0
            )
            do {
                try await manager.completeSignupAuthenticationForTesting(
                    publicKey: "pubky_test",
                    registerIdentity: {
                        if resetStep == "register" {
                            await PubkyProfileManager.clearLocalState()
                        }
                        return session
                    },
                    approveAuth: {
                        XCTAssertNotEqual(resetStep, "register", "Late registration must not authorize after reset")
                        if resetStep == "authorize" {
                            await PubkyProfileManager.clearLocalState()
                        }
                    },
                    activateIdentity: { _ in
                        XCTAssertEqual(resetStep, "activate", "Late approval must not activate after reset")
                        await PubkyProfileManager.clearLocalState()
                    }
                )
                XCTFail("Signup interrupted by reset must be abandoned")
            } catch is CancellationError {}
            XCTAssertNil(manager.publicKey)
            XCTAssertEqual(manager.authState, .idle)
            // The app starts over with a new one after a reset.
            XCTAssertFalse(PubkyProfileManager().isProfileSetupPending)
        }
        let manager = KeyDerivationProbeProfileManager()
        manager.deriveKeysOperation = {
            await PubkyProfileManager.clearLocalState()
            return ("pubky_test", "unused")
        }
        let homeserver = "3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let request = try PubkyAuthRequest.parse(url: "pubkyauth://direct_signup?hs=\(homeserver)")
        do {
            try await manager.approveSignupAuth(request: request)
            XCTFail("Keys derived from the wiped wallet must not register an identity")
        } catch is CancellationError {}
    }

    @MainActor
    func testASignupThroughALinkDiscardsTheLookAheadBeforeItRegisters() async throws {
        let homeserver = "3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let request = try PubkyAuthRequest.parse(url: "pubkyauth://direct_signup?hs=\(homeserver)")
        try await withEmptyIdentityStorage {
            let manager = KeyDerivationProbeProfileManager()
            manager.deriveKeysOperation = { (ringKeyA, "key") }
            var calls: [String] = []

            await XCTAssertThrowsErrorAsync {
                try await manager.approveSignupAuth(
                    request: request,
                    discardPreparedSignUp: { calls.append("discard") },
                    registerIdentity: { _, _, _, _ in
                        calls.append("register")
                        throw URLError(.notConnectedToInternet)
                    },
                    approve: { _, _ in }
                )
            }

            XCTAssertEqual(calls, ["discard", "register"])
        }
    }

    /// The sign-out comes and ends once the key is read, or once the homeserver has the new identity.
    @MainActor
    func testASignupThroughALinkEndsWithASignOutThatRanSinceItsKeyWasRead() async throws {
        let signOut: () async -> Void = {
            await PubkySessionService.shared.beginProfileTeardown()
            await PubkySessionService.shared.endProfileTeardown()
        }
        let homeserver = "3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let request = try PubkyAuthRequest.parse(url: "pubkyauth://direct_signup?hs=\(homeserver)")
        for isRegistered in [false, true] {
            try await withEmptyIdentityStorage {
                let manager = KeyDerivationProbeProfileManager()
                manager.deriveKeysOperation = {
                    if !isRegistered {
                        await signOut()
                    }
                    return (ringKeyA, "key")
                }
                var registrations = 0

                do {
                    try await manager.approveSignupAuth(
                        request: request,
                        registerIdentity: { secretKeyHex, _, _, epoch in
                            // As the session service, before it asks the homeserver.
                            let epoch = try await PubkySessionService.shared.admit(epoch)
                            registrations += 1
                            await signOut()
                            return PubkyRegisteredIdentity(
                                session: PubkyGrantSession(sessionSecret: "session", publicKey: ringKeyA, clientId: "", capabilities: ""),
                                secretKeyHex: secretKeyHex, teardownEpoch: epoch
                            )
                        },
                        approve: { _, _ in XCTFail("The sign-out ended it") }
                    )
                    XCTFail("The sign-out ended it")
                } catch PubkyServiceError.identityChanged {}

                XCTAssertEqual(registrations, isRegistered ? 1 : 0)
                XCTAssertNil(manager.publicKey)
            }
        }
    }

    /// The sign-out and the next sign-in, whose profile isn't stored yet, come during the activation.
    @MainActor
    func testASignupThroughALinkThatEndsLateLeavesTheNextSignInsSetupPending() async throws {
        for activates in [true, false] {
            try await withEmptyIdentityStorage {
                let publications = ProfilePublications()
                await publications.hold()
                let manager = PubkyProfileManager(profilePublisher: { try await publications.publish($0, expectedIdentity: $1) })
                var creation: Task<Void, Error>?

                await XCTAssertThrowsErrorAsync {
                    try await self.signUp(manager, as: ringKeyA) {
                        try await manager.signOut(performSessionCleanup: {})
                        creation = Task {
                            try await manager.createIdentity(
                                name: "Bob", bio: "", links: [], loadStoredSecretKey: { "key" }, signIn: { _, _ in ringKeyB }
                            )
                        }
                        await publications.waitUntilHeld(1)
                        if !activates {
                            throw PubkyServiceError.identityChanged
                        }
                    }
                }

                XCTAssertTrue(manager.isProfileSetupPending)
                XCTAssertTrue(PubkyProfileManager.isStoredProfileSetupPending)
                await publications.release()
                try await creation?.value
                XCTAssertEqual(manager.publicKey, ringKeyB)
                XCTAssertFalse(manager.isProfileSetupPending)
            }
        }
    }

    @MainActor
    func testSignupFinishesProfileSetupOnlyAfterActivation() async throws {
        let defaults = UserDefaults.standard
        let previousPending = defaults.object(forKey: "pubky_profile_setup_pending")
        defer { defaults.set(previousPending, forKey: "pubky_profile_setup_pending") }

        for failingStep in [nil, "register", "authorize", "activate"] {
            defaults.set(true, forKey: "pubky_profile_setup_pending")
            let manager = PubkyProfileManager()
            let session = PubkyRegisteredIdentity(
                session: PubkyGrantSession(sessionSecret: "session", publicKey: "pubky_test", clientId: "", capabilities: ""),
                secretKeyHex: "secret-key",
                teardownEpoch: 0
            )
            var events: [String] = []
            func perform(_ step: String) throws {
                // The wallet opens during the activation, so its public endpoints wait for the profile from there on.
                XCTAssertEqual(manager.isProfileSetupPending, step == "activate")
                XCTAssertNil(manager.publicKey)
                events.append(step)
                if step == failingStep {
                    throw PubkyServiceError.authFailed(step)
                }
            }

            do {
                try await manager.completeSignupAuthenticationForTesting(
                    publicKey: "pubky_test",
                    registerIdentity: {
                        try perform("register")
                        return session
                    },
                    approveAuth: { try perform("authorize") },
                    activateIdentity: {
                        XCTAssertEqual($0.session, session.session)
                        try perform("activate")
                    }
                )
                XCTAssertNil(failingStep)
                XCTAssertEqual(events, ["register", "authorize", "activate"])
                XCTAssertTrue(manager.isProfileSetupPending)
                XCTAssertEqual(manager.publicKey, "pubky_test")
                XCTAssertEqual(manager.authState, .authenticated)
            } catch {
                XCTAssertEqual(events.last, failingStep)
                XCTAssertFalse(manager.isProfileSetupPending)
                XCTAssertNil(manager.publicKey)
                XCTAssertEqual(manager.authState, .idle)
            }
        }
    }

    @MainActor
    func testSignupRejectsOverlapAndAllowsRetryAfterFailure() async throws {
        let defaults = UserDefaults.standard
        let previousPending = defaults.object(forKey: "pubky_profile_setup_pending")
        defer { defaults.set(previousPending, forKey: "pubky_profile_setup_pending") }

        let manager = PubkyProfileManager()
        let session = PubkyRegisteredIdentity(
            session: PubkyGrantSession(sessionSecret: "session", publicKey: "pubky_test", clientId: "", capabilities: ""),
            secretKeyHex: "secret-key",
            teardownEpoch: 0
        )
        var shouldFailActivation = true
        var activationCount = 0
        let v01Removals = TeardownEvents()
        PubkyProfileManager.removeV01EndpointsOnce = { v01Removals.record($0) }

        func rejectConcurrentSignup() async {
            do {
                try await manager.completeSignupAuthenticationForTesting(
                    publicKey: "pubky_other",
                    registerIdentity: {
                        XCTFail("Concurrent signup must not register an identity")
                        return session
                    },
                    approveAuth: { XCTFail("Concurrent signup must not authorize an app") },
                    activateIdentity: { _ in XCTFail("Concurrent signup must not activate or clear credentials") }
                )
                XCTFail("Expected concurrent signup to be rejected")
            } catch {
                guard case PubkySignupError.inProgress = error else {
                    XCTFail("Unexpected error: \(error)")
                    return
                }
            }
        }

        func completeSignup() async throws {
            try await manager.completeSignupAuthenticationForTesting(
                publicKey: "pubky_test",
                registerIdentity: {
                    await rejectConcurrentSignup()
                    return session
                },
                approveAuth: { await rejectConcurrentSignup() },
                activateIdentity: { _ in
                    await rejectConcurrentSignup()
                    activationCount += 1
                    if shouldFailActivation {
                        throw CancellationError()
                    }
                }
            )
        }

        do {
            try await completeSignup()
            XCTFail("Expected activation failure")
        } catch is CancellationError {}
        XCTAssertNil(manager.publicKey)
        XCTAssertFalse(manager.isProfileSetupPending)

        XCTAssertEqual(v01Removals.take(), [])

        shouldFailActivation = false
        try await completeSignup()
        XCTAssertEqual(v01Removals.take(), ["pubky_test"], "A removal still owed for the identity runs")
        XCTAssertEqual(activationCount, 2)
        XCTAssertEqual(manager.publicKey, "pubky_test")
        XCTAssertEqual(manager.authState, .authenticated)
        XCTAssertTrue(manager.isProfileSetupPending)
    }

    @MainActor
    func testSignupTimeoutAndCancellationIgnoreLateApprovalAndAllowRetry() async throws {
        let defaults = UserDefaults.standard
        let previousPending = defaults.object(forKey: "pubky_profile_setup_pending")
        defer { defaults.set(previousPending, forKey: "pubky_profile_setup_pending") }

        for cancelSignup in [false, true] {
            let manager = PubkyProfileManager()
            let session = PubkyRegisteredIdentity(
                session: PubkyGrantSession(sessionSecret: "session", publicKey: "pubky_first", clientId: "", capabilities: ""),
                secretKeyHex: "secret-key",
                teardownEpoch: 0
            )
            let approvalStarted = expectation(description: "Approval started")
            let signupFinished = expectation(description: "Signup stops without waiting for approval")
            let approvalFinished = expectation(description: "Late approval returns")
            var approvalContinuation: CheckedContinuation<Void, Never>?
            defer { approvalContinuation?.resume() }

            let signup = Task { @MainActor in
                defer { signupFinished.fulfill() }
                do {
                    try await manager.completeSignupAuthenticationForTesting(
                        publicKey: "pubky_first",
                        registerIdentity: { session },
                        approveAuth: {
                            await withCheckedContinuation {
                                approvalContinuation = $0
                                approvalStarted.fulfill()
                            }
                            approvalFinished.fulfill()
                        },
                        activateIdentity: { _ in XCTFail("Abandoned signup must never activate") },
                        authorizationTimeout: cancelSignup ? .seconds(30) : .milliseconds(20)
                    )
                    XCTFail("Expected signup to stop")
                } catch {
                    if cancelSignup {
                        XCTAssertTrue(error is CancellationError)
                    } else {
                        XCTAssertEqual((error as? URLError)?.code, .timedOut)
                    }
                }
            }

            await fulfillment(of: [approvalStarted], timeout: 2)
            if cancelSignup {
                signup.cancel()
            }
            await fulfillment(of: [signupFinished], timeout: 2)
            XCTAssertNil(manager.publicKey)
            XCTAssertFalse(manager.isProfileSetupPending)

            var didActivateRetry = false
            try await manager.completeSignupAuthenticationForTesting(
                publicKey: "pubky_retry",
                registerIdentity: { session },
                approveAuth: {},
                activateIdentity: { _ in didActivateRetry = true }
            )
            XCTAssertTrue(didActivateRetry)

            approvalContinuation?.resume()
            approvalContinuation = nil
            await fulfillment(of: [approvalFinished], timeout: 2)
            await signup.value
            XCTAssertEqual(manager.publicKey, "pubky_retry")
            XCTAssertEqual(manager.authState, .authenticated)
            XCTAssertTrue(manager.isProfileSetupPending)
        }
    }

    @MainActor
    func testIsAuthenticatedRequiresPublicKey() {
        let manager = PubkyProfileManager()

        manager.authState = .authenticated

        XCTAssertFalse(manager.isAuthenticated)
    }

    @MainActor
    func testRingAdoptedIdentityRequiresARingReferenceToTheSignedInPubky() {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        let manager = PubkyProfileManager()
        manager.publicKey = ringKeyA

        AdoptedPubkyReference.current = nil
        XCTAssertFalse(manager.isRingAdoptedIdentity, "Bitkit-created identity")

        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, bareRingKeyA)
        XCTAssertTrue(manager.isRingAdoptedIdentity, "Ring reference matches the signed-in pubky")

        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, ringKeyB)
        XCTAssertFalse(manager.isRingAdoptedIdentity, "Ring reference to another pubky")

        AdoptedPubkyReference.current = ("to.bitkit.other", ringKeyA)
        XCTAssertFalse(manager.isRingAdoptedIdentity, "Reference from another app")

        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, ringKeyA)
        manager.publicKey = nil
        XCTAssertFalse(manager.isRingAdoptedIdentity, "Signed out")
    }

    @MainActor
    func testDiscardingAnAbandonedSessionStopsThePaykitWalletFirst() async {
        let savedStop = PubkyProfileManager.stopPaykitWallet
        defer { PubkyProfileManager.stopPaykitWallet = savedStop }
        var events: [String] = []
        PubkyProfileManager.stopPaykitWallet = { _ in events.append("stop") }

        await PubkyProfileManager().discardAbandonedSessionForTesting(
            revokeSessionAccess: { events.append("revoke") },
            forgetSessionAccess: { events.append("forget") }
        )

        XCTAssertEqual(events, ["stop", "revoke"])
    }

    @MainActor
    func testDiscardAbandonedSessionForgetsLocalAccessWhenRevocationFails() async {
        let manager = PubkyProfileManager()
        var didRevokeSession = false
        var didForgetSession = false

        await manager.discardAbandonedSessionForTesting(
            revokeSessionAccess: {
                didRevokeSession = true
                throw PubkyServiceError.authFailed("offline")
            },
            forgetSessionAccess: {
                didForgetSession = true
            }
        )

        XCTAssertTrue(didRevokeSession)
        XCTAssertTrue(didForgetSession)
    }

    // MARK: - Profile load freshness

    @MainActor
    func testLoadProfileDropsAResultThatPredatesAProfileWrite() async throws {
        try await withRestoredProfileDefaults {
            let stub = RemoteProfileStub(holdsRequests: true)
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })

            let adoption = Task { try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA) }
            await stub.waitForRequests(1)
            let load = Task { await manager.loadProfile() }
            await stub.waitForRequests(2)

            await stub.setProfile(makeProfile(publicKey: ringKeyA, name: "Written"), for: ringKeyA)
            await stub.release(request: 0)
            _ = try await adoption.value
            await stub.setProfile(makeProfile(publicKey: ringKeyA, name: "Stale"), for: ringKeyA)
            await stub.release(request: 1)
            await load.value

            XCTAssertEqual(manager.profile?.name, "Written")
            XCTAssertEqual(manager.cachedName, "Written")
            XCTAssertFalse(manager.isLoadingProfile)
        }
    }

    /// Create Profile reads the profile while the load at the start can still run.
    @MainActor
    func testAProfileReadNeverReplacesTheResultOfALaterOne() async {
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer { PubkyProfileManager.publishPublicEndpoints = publish }
        PubkyProfileManager.publishPublicEndpoints = {}
        // The answers of the read that began first and of the later one, nil for none found, and which of them ends first.
        let cases: [(earlier: String?, later: String?, endsFirst: Int, shown: String?)] = [
            (nil, "Later", 1, "Later"),
            ("Earlier", "Later", 1, "Later"),
            ("Earlier", nil, 1, nil),
            (nil, "Later", 0, "Later"),
            ("Earlier", nil, 0, nil),
        ]
        for restoresLater in [true, false] {
            for (earlier, later, endsFirst, shown) in cases {
                let name = "\(earlier ?? "none"), then \(later ?? "none"), \(endsFirst) first, restores later: \(restoresLater)"
                await withRestoredProfileDefaults {
                    UserDefaults.standard.removeObject(forKey: "pubky_profile_name")
                    UserDefaults.standard.removeObject(forKey: "pubky_profile_owner")
                    UserDefaults.standard.set(true, forKey: "pubky_profile_setup_pending")
                    let stub = RemoteProfileStub(holdsRequests: true, caseName: name)
                    let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
                    manager.publicKey = ringKeyA
                    var reads: [Task<Void, Never>] = []
                    for restores in [!restoresLater, restoresLater] {
                        reads.append(Task {
                            if restores {
                                _ = try? await manager.loadProfileToRestore(publicKey: ringKeyA)
                            } else {
                                await manager.loadProfile()
                            }
                        })
                        await stub.waitForRequests(reads.count)
                    }

                    for index in [endsFirst, 1 - endsFirst] {
                        var answer = [earlier, later][index].map { makeProfile(publicKey: ringKeyA, name: $0) }
                        answer?.revision = "revision"
                        await stub.setProfile(answer, for: ringKeyA)
                        await stub.release(request: index)
                        await reads[index].value
                    }

                    XCTAssertEqual(manager.profile?.name, shown, name)
                    XCTAssertEqual(manager.cachedName, shown, name)
                    XCTAssertEqual(manager.isProfileSetupPending, shown == nil, name)
                    XCTAssertFalse(manager.isLoadingProfile, name)
                }
            }
        }
    }

    /// The load at the start can hang while Create Profile's own read already ended.
    @MainActor
    func testALoadOvertakenByALaterReadHoldsBackNoNewOne() async {
        await withRestoredProfileDefaults {
            var profile = makeProfile(publicKey: ringKeyA, name: "Later")
            profile.revision = "revision"
            let stub = RemoteProfileStub(profiles: [ringKeyA: profile], holdsRequests: true)
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            manager.publicKey = ringKeyA
            let overtaken = Task { await manager.loadProfile() }
            await stub.waitForRequests(1)
            let later = Task { try? await manager.loadProfileToRestore(publicKey: ringKeyA) }
            await stub.waitForRequests(2)
            XCTAssertTrue(manager.isLoadingProfile)

            await stub.release(request: 1)
            _ = await later.value
            XCTAssertFalse(manager.isLoadingProfile)

            let next = Task { await manager.loadProfile() }
            await stub.waitForRequests(3)
            await stub.release(request: 0)
            await overtaken.value
            XCTAssertTrue(manager.isLoadingProfile, "The next load still runs")
            await stub.release(request: 2)
            await next.value
            XCTAssertFalse(manager.isLoadingProfile)
            XCTAssertEqual(manager.profile?.name, "Later")
        }
    }

    @MainActor
    func testLoadProfileDropsAResultThatPredatesSignOutEvenForTheSameKey() async {
        await withRestoredProfileDefaults {
            let stub = RemoteProfileStub(
                profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Stale")],
                holdsRequests: true
            )
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            manager.publicKey = ringKeyA

            let load = Task { await manager.loadProfile() }
            await stub.waitForRequests(1)
            manager.clearAuthenticatedStateForTesting()
            manager.publicKey = ringKeyA
            await stub.release(request: 0)
            await load.value

            XCTAssertNil(manager.profile)
            XCTAssertNil(manager.cachedName)
        }
    }

    @MainActor
    func testSessionRecoveryReloadsMissingProfileWithoutReauthenticationOrWaiting() async {
        await withRestoredProfileDefaults {
            UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Recovered")])
            await stub.makeUnreachable(ringKeyA)
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            manager.publicKey = ringKeyA
            manager.authState = .authenticated
            manager.isInitialized = true
            let session = manager.currentSession
            await manager.loadProfile()
            XCTAssertNil(manager.profile)

            await stub.makeReachable(ringKeyA)
            await stub.setHoldsRequests(true)
            for _ in 0 ..< 3 {
                await manager.restoreSessionIfNeeded(hasStoredIdentity: {
                    XCTFail("An active identity must not inspect or import saved credentials")
                    return false
                })
            }
            await stub.waitForRequests(2)
            XCTAssertTrue(manager.isLoadingProfile)
            XCTAssertEqual(manager.currentSession, session)
            let heldRequests = await stub.requests
            XCTAssertEqual(heldRequests, [ringKeyA, ringKeyA])

            await stub.release(request: 1)
            await waitUntil("the missing profile recovers") { manager.profile?.name == "Recovered" }
            await manager.restoreSessionIfNeeded()
            await Task.yield()
            let completedRequests = await stub.requests
            XCTAssertEqual(completedRequests, [ringKeyA, ringKeyA])
            XCTAssertEqual(manager.cachedName, "Recovered")
        }
    }

    @MainActor
    func testSessionRecoveryDoesNotRefetchProfileWhileSetupIsPending() async {
        await withRestoredProfileDefaults {
            UserDefaults.standard.set(true, forKey: "pubky_profile_setup_pending")
            let unexpectedRead = expectation(description: "An unfinished profile does not need a remote read")
            unexpectedRead.isInverted = true
            let stub = RemoteProfileStub()
            let manager = PubkyProfileManager(remoteProfileResolver: {
                unexpectedRead.fulfill()
                return try await stub.resolve($0)
            })
            manager.publicKey = ringKeyA
            manager.authState = .authenticated
            manager.isInitialized = true
            let session = manager.currentSession
            XCTAssertTrue(manager.isProfileSetupPending)
            XCTAssertNotNil(manager.automaticPaykitSession)

            for _ in 0 ..< 3 {
                await manager.restoreSessionIfNeeded(hasStoredIdentity: {
                    XCTFail("An active identity must not reload saved credentials")
                    return false
                })
            }
            await fulfillment(of: [unexpectedRead], timeout: 0.2)
            let requests = await stub.requests
            XCTAssertTrue(requests.isEmpty)
            XCTAssertEqual(manager.currentSession, session)
            XCTAssertTrue(manager.isProfileSetupPending)
        }
    }

    @MainActor
    func testSessionRecoveryDropsMissingProfileResultFromClearedStateWithSameKey() async {
        await withRestoredProfileDefaults {
            UserDefaults.standard.set(false, forKey: "pubky_profile_setup_pending")
            let stub = RemoteProfileStub(
                profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Stale")],
                holdsRequests: true
            )
            let manager = ObservedProfileReadManager(remoteProfileResolver: { try await stub.resolve($0) })
            manager.publicKey = ringKeyA
            manager.authState = .authenticated
            manager.isInitialized = true

            await manager.restoreSessionIfNeeded()
            await stub.waitForRequests(1)
            manager.clearAuthenticatedStateForTesting()
            manager.publicKey = ringKeyA
            manager.authState = .authenticated
            await stub.release(request: 0)
            await waitUntil("the old profile read finishes") { manager.completedReads == 1 }
            XCTAssertNil(manager.profile)
            XCTAssertNil(manager.cachedName)
        }
    }

    // MARK: - Profile saves

    /// The review regression: a remembered Ring profile with tags was removed remotely. Adoption reuses its cached row and
    /// the follow-up lookup is held. The user removes a tag on Profile while the publication is held, the lookup then finds
    /// the profile missing, and only then does the publication succeed.
    @MainActor
    func testProfileSaveKeepsTheSavedProfileWhenAnOlderRefreshFindsItMissing() async throws {
        try await withRestoredProfileDefaults {
            let tagged = PubkyProfile(
                publicKey: ringKeyA, name: "Alice", bio: "bio", imageUrl: nil, links: [], tags: ["friend", "work"], status: nil
            )
            let stub = RemoteProfileStub(profiles: [ringKeyA: tagged])
            let publications = ProfilePublications()
            await publications.hold()
            let manager = PubkyProfileManager(
                remoteProfileResolver: { try await stub.resolve($0) },
                profilePublisher: { try await publications.publish($0, expectedIdentity: $1) }
            )
            await manager.loadRingIdentityProfiles([bareRingKeyA])
            await stub.setProfile(nil, for: ringKeyA)
            await stub.setHoldsRequests(true)

            let v01Removals = TeardownEvents()
            PubkyProfileManager.removeV01EndpointsOnce = { v01Removals.record($0) }
            let adopted = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA)
            XCTAssertEqual(adopted?.tags, ["friend", "work"], "Adoption reuses the cached row")
            XCTAssertEqual(v01Removals.take(), [ringKeyA], "A removal still owed for the identity runs")
            await stub.waitForRequests(2)

            let save = Task {
                try await manager.saveProfileForTesting(name: "Alice", bio: "bio", links: [], tags: ["friend"])
            }
            await publications.waitUntilHeld(1)
            await stub.release(request: 1)
            await waitUntil("the refresh finds the profile missing") { !manager.isLoadingProfile }

            XCTAssertFalse(manager.isProfileSetupPending, "A missing profile found while a save publishes it starts no profile setup")
            XCTAssertFalse(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"))
            XCTAssertEqual(manager.profile?.tags, ["friend", "work"], "Nor does it clear the profile while the save runs")

            await publications.release()
            _ = try await save.value

            let defaults = UserDefaults.standard
            XCTAssertEqual(manager.profile?.tags, ["friend"], "The edited profile shows")
            XCTAssertEqual(manager.profile?.publicKey, ringKeyA)
            XCTAssertFalse(manager.isProfileSetupPending, "So Create Profile is not prompted")
            XCTAssertFalse(defaults.bool(forKey: "pubky_profile_setup_pending"))
            XCTAssertEqual(defaults.string(forKey: "pubky_profile_name"), "Alice")
            XCTAssertEqual(defaults.string(forKey: "pubky_profile_owner"), ringKeyA)
            let published = await publications.published
            XCTAssertEqual(published.map(\.tags), [["friend"]])

            let relaunched = PubkyProfileManager()
            XCTAssertFalse(relaunched.isProfileSetupPending, "Nor is setup pending after a relaunch")
            XCTAssertEqual(relaunched.cachedName, "Alice")
        }
    }

    @MainActor
    func testAProfileCreatedAgainOnPubkyAppEndsItsSetup() async {
        await withRestoredProfileDefaults {
            let publish = PubkyProfileManager.publishPublicEndpoints
            defer { PubkyProfileManager.publishPublicEndpoints = publish }
            var endpointsPublished = 0
            PubkyProfileManager.publishPublicEndpoints = {
                XCTAssertFalse(PubkyProfileManager.isStoredProfileSetupPending)
                endpointsPublished += 1
            }
            let stub = RemoteProfileStub()
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            manager.publicKey = ringKeyA
            await manager.loadProfile()
            XCTAssertTrue(manager.isProfileSetupPending, "Deleted on pubky.app")

            var profile = makeProfile(publicKey: ringKeyA, name: "Alice")
            await stub.setProfile(profile, for: ringKeyA)
            await manager.loadProfile()
            XCTAssertTrue(manager.isProfileSetupPending, "Only Bitkit's own copy, which has no revision")
            XCTAssertEqual(endpointsPublished, 0)

            profile.revision = "revision"
            await stub.setProfile(profile, for: ringKeyA)
            await manager.loadProfile()
            XCTAssertEqual(manager.profile?.revision, "revision")
            XCTAssertFalse(manager.isProfileSetupPending)
            XCTAssertFalse(PubkyProfileManager().isProfileSetupPending, "Nor is setup pending after a relaunch")
            XCTAssertEqual(endpointsPublished, 1, "Anyone can pay from now on")

            await manager.loadProfile()
            XCTAssertEqual(endpointsPublished, 1, "A later load changes nothing about that")
        }
    }

    /// A setup stays pending while only Bitkit's own copy of the profile exists, and prompts Create Profile on every launch.
    /// A saved profile ends it.
    @MainActor
    func testProfileSaveEndsAPendingProfileSetup() async throws {
        try await withRestoredProfileDefaults {
            UserDefaults.standard.set(true, forKey: "pubky_profile_setup_pending")
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
            let publications = ProfilePublications()
            let manager = PubkyProfileManager(
                remoteProfileResolver: { try await stub.resolve($0) },
                profilePublisher: { try await publications.publish($0, expectedIdentity: $1) }
            )
            manager.publicKey = ringKeyA
            await manager.loadProfile()
            XCTAssertTrue(manager.isProfileSetupPending)
            let publish = PubkyProfileManager.publishPublicEndpoints
            defer { PubkyProfileManager.publishPublicEndpoints = publish }
            var endpointsPublished = 0
            PubkyProfileManager.publishPublicEndpoints = {
                XCTAssertFalse(PubkyProfileManager.isStoredProfileSetupPending)
                endpointsPublished += 1
            }

            try await manager.saveProfileForTesting(name: "Alice", bio: "bio", links: [], tags: ["friend"])

            XCTAssertEqual(manager.profile?.tags, ["friend"])
            XCTAssertFalse(manager.isProfileSetupPending)
            XCTAssertFalse(PubkyProfileManager().isProfileSetupPending, "Nor is setup pending after a relaunch")
            XCTAssertEqual(endpointsPublished, 1, "Anyone can pay from now on")

            try await manager.saveProfileForTesting(name: "Alice", bio: "bio", links: [], tags: [])
            XCTAssertEqual(endpointsPublished, 1, "A later edit changes nothing about that")
        }
    }

    /// Create Profile saved while the setup was still pending. Nothing is published for a pubky whose profile isn't stored.
    @MainActor
    func testCreatingTheProfileOfASignedInPubkyEndsItsSetup() async throws {
        try await withRestoredProfileDefaults {
            let publish = PubkyProfileManager.publishPublicEndpoints
            defer { PubkyProfileManager.publishPublicEndpoints = publish }
            UserDefaults.standard.set(true, forKey: "pubky_profile_setup_pending")
            let publications = ProfilePublications()
            let manager = PubkyProfileManager(profilePublisher: { try await publications.publish($0, expectedIdentity: $1) })
            manager.publicKey = ringKeyA
            var endpointsPublished = 0
            PubkyProfileManager.publishPublicEndpoints = {
                XCTAssertFalse(PubkyProfileManager.isStoredProfileSetupPending)
                XCTAssertEqual(manager.profile?.name, "Alice", "Only once the profile is stored")
                endpointsPublished += 1
            }

            await publications.hold()
            let failing = Task { try await manager.createIdentity(name: "Alice", bio: "", links: []) }
            await publications.waitUntilHeld(1)
            await publications.release(failing: true)
            let failed = await failing.result
            XCTAssertThrowsError(try failed.get())
            XCTAssertTrue(manager.isProfileSetupPending, "It wasn't stored")
            XCTAssertEqual(endpointsPublished, 0)

            try await manager.createIdentity(name: "Alice", bio: "", links: [])
            XCTAssertFalse(manager.isProfileSetupPending)
            XCTAssertFalse(PubkyProfileManager().isProfileSetupPending, "Nor is setup pending after a relaunch")
            XCTAssertEqual(endpointsPublished, 1, "Anyone can pay from now on")
        }
    }

    /// The save was admitted, but before its publication returns the user signs out and adopts another identity, which has
    /// no profile and so starts profile setup.
    @MainActor
    func testProfileSaveThatAnotherIdentityOvertakesLeavesThatIdentitysSetupAlone() async throws {
        try await withRestoredProfileDefaults {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
            let publications = ProfilePublications()
            await publications.hold()
            let manager = PubkyProfileManager(
                remoteProfileResolver: { try await stub.resolve($0) },
                profilePublisher: { try await publications.publish($0, expectedIdentity: $1) }
            )
            manager.publicKey = ringKeyA
            await manager.loadProfile()

            let save = Task {
                try await manager.saveProfileForTesting(name: "Alice", bio: "bio", links: [], tags: ["friend"])
            }
            await publications.waitUntilHeld(1)
            manager.clearAuthenticatedStateForTesting()
            let adopted = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyB)
            XCTAssertNil(adopted)
            XCTAssertTrue(manager.isProfileSetupPending)

            await publications.release()
            _ = try await save.value

            XCTAssertEqual(manager.publicKey, ringKeyB)
            XCTAssertTrue(manager.isProfileSetupPending, "The next identity still sets its profile up")
            XCTAssertTrue(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"))
            XCTAssertNil(manager.profile, "The earlier identity's profile is not shown for the next one")
            XCTAssertNil(manager.cachedName)
        }
    }

    /// Edit Profile's Save binds the edit to the session it was tapped in. The user signs out and adopts another identity,
    /// which has no profile and so starts profile setup, while the new avatar still uploads.
    @MainActor
    func testProfileEditThatASessionChangeOvertakesDuringItsAvatarUploadStopsQuietly() async {
        let avatar = makeAvatarImage()
        for uploadSucceeds in [true, false] {
            let message = uploadSucceeds ? "after an upload that succeeds" : "after an upload that fails"
            await withRestoredProfileDefaults(case: message) {
                try await withStoredSessionSecret {
                    let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
                    let publications = ProfilePublications()
                    let uploads = AvatarUploads()
                    await uploads.hold()
                    let manager = PubkyProfileManager(
                        remoteProfileResolver: { try await stub.resolve($0) },
                        profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
                        avatarUploader: { try await uploads.upload($0, expectedIdentity: $1) }
                    )
                    manager.publicKey = ringKeyA
                    await manager.loadProfile()

                    let save = Task {
                        try await manager.saveProfile(name: "Alice", bio: "bio", links: [], tags: ["friend"], avatarImage: avatar, baseRevision: "r1")
                    }
                    await uploads.waitUntilHeld(1)
                    manager.clearAuthenticatedStateForTesting()
                    let adopted = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyB)
                    XCTAssertNil(adopted, message)
                    XCTAssertTrue(manager.isProfileSetupPending, message)

                    await uploads.release(failing: !uploadSucceeds)
                    let isSaved = try await save.value

                    XCTAssertFalse(isSaved, "Nothing is reported saved, so no toast shows and the screen does not navigate, \(message)")
                    let uploadIdentities = await uploads.expectedIdentities
                    XCTAssertEqual(uploadIdentities, [ringKeyA], "The upload is for the identity Save was tapped in, \(message)")
                    let publicationIdentities = await publications.expectedIdentities
                    XCTAssertEqual(publicationIdentities, [], "Nothing is published once the session changed, \(message)")
                    XCTAssertEqual(manager.publicKey, ringKeyB, message)
                    XCTAssertTrue(manager.isProfileSetupPending, "The next identity still sets its profile up, \(message)")
                    XCTAssertTrue(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"), message)
                    XCTAssertNil(manager.profile, "The earlier identity's profile is not shown for the next one, \(message)")
                    XCTAssertNil(manager.cachedName, message)
                }
            }
        }
    }

    /// The edit's publication waits for the SDK while the user signs out and adopts another identity. The SDK refuses it for
    /// the identity that signed out, so the next identity's profile is not overwritten, and the edit reports nothing.
    @MainActor
    func testProfileEditThatASessionChangeOvertakesWhileItPublishesWritesNothing() async {
        let avatar = makeAvatarImage()
        for withAvatar in [false, true] {
            let message = withAvatar ? "with a new avatar" : "without a new avatar"
            await withRestoredProfileDefaults(case: message) {
                try await withStoredSessionSecret {
                    let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
                    let publications = ProfilePublications()
                    await publications.signIn(ringKeyA)
                    await publications.hold()
                    let uploads = AvatarUploads()
                    let manager = PubkyProfileManager(
                        remoteProfileResolver: { try await stub.resolve($0) },
                        profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
                        avatarUploader: { try await uploads.upload($0, expectedIdentity: $1) }
                    )
                    manager.publicKey = ringKeyA
                    await manager.loadProfile()

                    let save = Task {
                        try await manager.saveProfile(
                            name: "Alice",
                            bio: "bio",
                            links: [],
                            tags: ["friend"],
                            avatarImage: withAvatar ? avatar : nil,
                            baseRevision: "r1"
                        )
                    }
                    await publications.waitUntilHeld(1)
                    manager.clearAuthenticatedStateForTesting()
                    _ = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyB)
                    await publications.signIn(ringKeyB)

                    await publications.release()
                    let isSaved = try await save.value

                    XCTAssertFalse(isSaved, "Nothing is reported saved, so no toast shows and the screen does not navigate, \(message)")
                    let published = await publications.published
                    XCTAssertEqual(published, [], "The next identity's profile is not overwritten, \(message)")
                    let publicationIdentities = await publications.expectedIdentities
                    XCTAssertEqual(publicationIdentities, [ringKeyA], "The publication is for the identity Save was tapped in, \(message)")
                    let uploadIdentities = await uploads.expectedIdentities
                    XCTAssertEqual(uploadIdentities, withAvatar ? [ringKeyA] : [], message)
                    XCTAssertEqual(manager.publicKey, ringKeyB, message)
                    XCTAssertTrue(manager.isProfileSetupPending, "The next identity still sets its profile up, \(message)")
                    XCTAssertNil(manager.profile, message)
                    XCTAssertNil(manager.cachedName, message)
                }
            }
        }
    }

    /// The SDK refuses the publication because another identity is signed in while the session still looks current, as it
    /// can for a sign-in the session has not caught up with. The edit treats the refusal as stale: it reports nothing and
    /// leaves the profile and a pending setup as they were.
    @MainActor
    func testProfileEditTheSdkRefusesForAnotherIdentityIsDroppedQuietly() async throws {
        try await withRestoredProfileDefaults {
            try await withStoredSessionSecret {
                UserDefaults.standard.set(true, forKey: "pubky_profile_setup_pending")
                let loaded = makeProfile(publicKey: ringKeyA, name: "Alice")
                let stub = RemoteProfileStub(profiles: [ringKeyA: loaded])
                let publications = ProfilePublications()
                await publications.signIn(ringKeyB)
                let manager = PubkyProfileManager(
                    remoteProfileResolver: { try await stub.resolve($0) },
                    profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
                    avatarUploader: { _, _ in uploadedAvatarUri }
                )
                manager.publicKey = ringKeyA
                await manager.loadProfile()

                let isSaved = try await manager.saveProfile(name: "Alice", bio: "new bio", links: [], tags: ["friend"])

                XCTAssertFalse(isSaved, "Nothing is reported saved, so no toast shows and the screen does not navigate")
                let published = await publications.published
                XCTAssertEqual(published, [])
                XCTAssertEqual(manager.profile?.publicKey, ringKeyA, "The profile is left as it was")
                XCTAssertEqual(manager.profile?.bio, loaded.bio)
                XCTAssertEqual(manager.profile?.tags, loaded.tags)
                XCTAssertTrue(manager.isProfileSetupPending, "So is the pending setup")
                XCTAssertTrue(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"))
            }
        }
    }

    /// An avatar upload refused for another identity while the session still looks current is stale like a refused
    /// publication: the edit reports nothing and publishes nothing.
    @MainActor
    func testProfileEditWhoseAvatarUploadIsRefusedForAnotherIdentityIsDroppedQuietly() async throws {
        try await withRestoredProfileDefaults {
            try await withStoredSessionSecret {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
                let publications = ProfilePublications()
                let manager = PubkyProfileManager(
                    remoteProfileResolver: { try await stub.resolve($0) },
                    profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
                    avatarUploader: { _, _ in throw PubkyServiceError.identityChanged }
                )
                manager.publicKey = ringKeyA
                await manager.loadProfile()

                let isSaved = try await manager.saveProfile(
                    name: "Alice",
                    bio: "new bio",
                    links: [],
                    tags: ["friend"],
                    avatarImage: makeAvatarImage(),
                    baseRevision: "r1"
                )

                XCTAssertFalse(isSaved, "Nothing is reported saved, so no toast shows and the screen does not navigate")
                let publicationIdentities = await publications.expectedIdentities
                XCTAssertEqual(publicationIdentities, [], "Nothing is published")
                XCTAssertEqual(manager.profile?.bio, "bio", "The profile is left as it was")
            }
        }
    }

    /// An avatar upload that fails while the session is current, such as without a live session, reports the upload's own
    /// error, which Edit Profile shows, and publishes nothing.
    @MainActor
    func testProfileEditReportsTheAvatarUploadsOwnError() async throws {
        try await withRestoredProfileDefaults {
            try await withStoredSessionSecret {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
                let publications = ProfilePublications()
                let manager = PubkyProfileManager(
                    remoteProfileResolver: { try await stub.resolve($0) },
                    profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
                    avatarUploader: { _, _ in throw NoLiveSessionUploadError() }
                )
                manager.publicKey = ringKeyA
                await manager.loadProfile()

                do {
                    _ = try await manager.saveProfile(
                        name: "Alice",
                        bio: "new bio",
                        links: [],
                        tags: [],
                        avatarImage: makeAvatarImage(),
                        baseRevision: "r1"
                    )
                    XCTFail("Expected the upload's error")
                } catch {
                    XCTAssertEqual(error.localizedDescription, NoLiveSessionUploadError().localizedDescription)
                }
                let publicationIdentities = await publications.expectedIdentities
                XCTAssertEqual(publicationIdentities, [])
            }
        }
    }

    @MainActor
    func testProfileEditWithAnAvatarPublishesTheUploadedAvatarForItsIdentity() async throws {
        try await withRestoredProfileDefaults {
            try await withStoredSessionSecret {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
                let publications = ProfilePublications()
                await publications.signIn(ringKeyA)
                let uploads = AvatarUploads()
                let manager = PubkyProfileManager(
                    remoteProfileResolver: { try await stub.resolve($0) },
                    profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
                    avatarUploader: { try await uploads.upload($0, expectedIdentity: $1) }
                )
                manager.publicKey = ringKeyA
                await manager.loadProfile()

                let isSaved = try await manager.saveProfile(
                    name: "Alice",
                    bio: "new bio",
                    links: [],
                    tags: ["friend"],
                    avatarImage: makeAvatarImage(),
                    baseRevision: "r1"
                )

                XCTAssertTrue(isSaved)
                let uploadIdentities = await uploads.expectedIdentities
                XCTAssertEqual(uploadIdentities, [ringKeyA])
                let publicationIdentities = await publications.expectedIdentities
                XCTAssertEqual(publicationIdentities, [ringKeyA])
                let published = await publications.published
                XCTAssertEqual(published.map(\.image), [uploadedAvatarUri])
                XCTAssertEqual(manager.profile?.imageUrl, uploadedAvatarUri)
                XCTAssertEqual(manager.profile?.bio, "new bio")
                XCTAssertEqual(manager.profile?.tags, ["friend"])
            }
        }
    }

    /// Save on a profile screen while nothing is signed in, such as during a sign-out, does nothing and reports nothing.
    @MainActor
    func testProfileEditWithoutASignedInSessionSavesNothing() async throws {
        try await withRestoredProfileDefaults {
            let publications = ProfilePublications()
            let uploads = AvatarUploads()
            let manager = PubkyProfileManager(
                profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
                avatarUploader: { try await uploads.upload($0, expectedIdentity: $1) }
            )

            let isSaved = try await manager.saveProfile(name: "Alice", bio: "bio", links: [], tags: [], avatarImage: makeAvatarImage())

            XCTAssertFalse(isSaved)
            let uploadIdentities = await uploads.expectedIdentities
            XCTAssertEqual(uploadIdentities, [])
            let publicationIdentities = await publications.expectedIdentities
            XCTAssertEqual(publicationIdentities, [])
        }
    }

    /// The QA regression: after adopting a cached Ring row whose profile was removed remotely, the user saves an edit with a
    /// new avatar while the follow-up refresh is held. The refresh found the profile missing while the avatar still
    /// uploaded, before the edit's write dropped older reads, so it cleared the profile and started profile setup, and
    /// MainNav opened Create Profile during Save.
    @MainActor
    func testProfileEditKeepsTheProfileWhenAnOlderRefreshFindsItMissingWhileItsAvatarUploads() async throws {
        try await withRestoredProfileDefaults {
            try await withStoredSessionSecret {
                let stub = RemoteProfileStub()
                let publications = ProfilePublications()
                let uploads = AvatarUploads()
                await uploads.hold()
                let manager = try await makeManagerAdoptingARemovedRingProfile(stub: stub, publications: publications, uploads: uploads)
                let avatar = makeAvatarImage()

                let save = Task {
                    try await manager.saveProfile(name: "Alice", bio: "bio", links: [], tags: ["friend"], avatarImage: avatar, baseRevision: "r1")
                }
                await uploads.waitUntilHeld(1)
                await stub.release(request: 1)
                await waitUntil("the refresh finds the profile missing") { !manager.isLoadingProfile }

                XCTAssertFalse(manager.isProfileSetupPending, "A missing profile found while the avatar uploads starts no profile setup")
                XCTAssertFalse(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"))
                XCTAssertEqual(manager.profile?.tags, ["friend", "work"], "Nor does it clear the profile while the avatar uploads")
                XCTAssertEqual(manager.cachedName, "Alice")

                await uploads.release()
                let isSaved = try await save.value

                XCTAssertTrue(isSaved)
                XCTAssertEqual(manager.profile?.tags, ["friend"], "The edited profile shows")
                XCTAssertEqual(manager.profile?.imageUrl, uploadedAvatarUri)
                XCTAssertFalse(manager.isProfileSetupPending, "So Create Profile is not prompted")
                XCTAssertFalse(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"))
                let published = await publications.published
                XCTAssertEqual(published.map(\.image), [uploadedAvatarUri])
                let requests = await stub.requests
                XCTAssertEqual(requests.count, 2, "A saved edit reads nothing again")
            }
        }
    }

    /// The edit dropped the refresh of the reused row profile when it started. When its avatar upload then fails while its
    /// session is still signed in, the edit wrote nothing, so that refresh runs again rather than leaving the reused profile
    /// unchecked: it finds the profile missing and starts profile setup, as it would have without the edit. The dropped
    /// refresh itself decides nothing, whether it lands while the avatar uploads or only after the upload failed.
    @MainActor
    func testProfileEditWhoseAvatarUploadFailsRunsTheRefreshItDroppedAgain() async {
        let avatar = makeAvatarImage()
        for droppedRefreshLandsFirst in [true, false] {
            let message = droppedRefreshLandsFirst ? "dropped refresh lands during the upload" : "dropped refresh lands after the upload failed"
            await withRestoredProfileDefaults(case: message) {
                try await withStoredSessionSecret {
                    let stub = RemoteProfileStub(caseName: message)
                    let publications = ProfilePublications()
                    let uploads = AvatarUploads()
                    await uploads.hold()
                    let manager = try await makeManagerAdoptingARemovedRingProfile(stub: stub, publications: publications, uploads: uploads)

                    let save = Task {
                        try await manager.saveProfile(name: "Alice", bio: "bio", links: [], tags: ["friend"], avatarImage: avatar, baseRevision: "r1")
                    }
                    await uploads.waitUntilHeld(1)
                    if droppedRefreshLandsFirst {
                        await stub.release(request: 1)
                        await waitUntil("\(message): the dropped refresh finishes") { !manager.isLoadingProfile }
                    }
                    await uploads.release(failing: true)
                    do {
                        _ = try await save.value
                        XCTFail("Expected the upload's error, \(message)")
                    } catch {
                        XCTAssertTrue(error is AvatarUploadError, "\(message): \(error)")
                    }
                    XCTAssertFalse(manager.isProfileSetupPending, "Nothing changes before the refresh that runs again answers, \(message)")
                    XCTAssertEqual(manager.profile?.tags, ["friend", "work"], message)

                    await stub.waitForRequests(3)
                    if !droppedRefreshLandsFirst {
                        await stub.release(request: 1)
                    }
                    await stub.release(request: 2)
                    await waitUntil("\(message): the refresh that runs again starts profile setup") { manager.isProfileSetupPending }

                    XCTAssertTrue(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"), message)
                    XCTAssertNil(manager.profile, message)
                    XCTAssertNil(manager.cachedName, message)
                    XCTAssertEqual(manager.publicKey, ringKeyA, message)
                    let requests = await stub.requests
                    XCTAssertEqual(requests, [ringKeyA, ringKeyA, ringKeyA], "Only the dropped refresh runs again, \(message)")
                    let publicationIdentities = await publications.expectedIdentities
                    XCTAssertEqual(publicationIdentities, [], "Nothing is published, \(message)")
                }
            }
        }
    }

    /// A failed edit whose session ended meanwhile reads nothing again: the refresh it dropped was for a session the user
    /// has left, and the next session's state is not this edit's to touch.
    @MainActor
    func testProfileEditThatFailsAfterItsSessionEndedRunsNothingAgain() async throws {
        try await withRestoredProfileDefaults {
            try await withStoredSessionSecret {
                let stub = RemoteProfileStub()
                let publications = ProfilePublications()
                let uploads = AvatarUploads()
                await uploads.hold()
                let manager = try await makeManagerAdoptingARemovedRingProfile(stub: stub, publications: publications, uploads: uploads)
                let avatar = makeAvatarImage()

                let save = Task {
                    try await manager.saveProfile(name: "Alice", bio: "bio", links: [], tags: ["friend"], avatarImage: avatar, baseRevision: "r1")
                }
                await uploads.waitUntilHeld(1)
                manager.clearAuthenticatedStateForTesting()
                await uploads.release(failing: true)
                let isSaved = try await save.value
                await stub.release(request: 1)
                await waitUntil("the dropped refresh finishes") { !manager.isLoadingProfile }

                XCTAssertFalse(isSaved, "An edit whose session ended reports nothing")
                let requests = await stub.requests
                XCTAssertEqual(requests.count, 2, "Nothing is read again for a session that ended")
                XCTAssertNil(manager.publicKey)
                XCTAssertFalse(manager.isProfileSetupPending)
            }
        }
    }

    /// The QA regression: a tag change on Profile, saved while an avatar edit still uploads, fails. It used to run the
    /// refresh it dropped again under the avatar edit's generation, so a refresh that found the profile missing cleared
    /// the profile and started profile setup while the avatar edit was still saving, and that edit then published over
    /// the cleared profile. Nothing runs again while a save is in flight, and a save that publishes makes the dropped
    /// refresh moot, whichever of the two saves fails.
    @MainActor
    func testOverlappingProfileSavesRerunNoDroppedRefreshWhenOneOfThemSaves() async {
        let avatar = makeAvatarImage()
        for avatarEditSaves in [true, false] {
            let message = avatarEditSaves ? "the tag save fails, then the avatar edit saves" : "the avatar edit fails, then the tag save saves"
            await withRestoredProfileDefaults(case: message) {
                try await withStoredSessionSecret {
                    let stub = RemoteProfileStub(caseName: message)
                    let publications = ProfilePublications()
                    let uploads = AvatarUploads()
                    let manager = try await makeManagerAdoptingARemovedRingProfile(stub: stub, publications: publications, uploads: uploads)
                    // The dropped refresh stays held; anything read later finds the profile missing at once.
                    await stub.setHoldsRequests(false)

                    await publications.hold()
                    let tagSave = Task {
                        try await manager.saveProfile(name: "Alice", bio: "bio", links: [], tags: ["friend"])
                    }
                    await publications.waitUntilHeld(1)
                    await uploads.hold()
                    let avatarEdit = Task {
                        try await manager.saveProfile(
                            name: "Alice",
                            bio: "bio",
                            links: [],
                            tags: ["friend", "work"],
                            avatarImage: avatar,
                            baseRevision: "r1"
                        )
                    }
                    await uploads.waitUntilHeld(1)

                    let failedSave = avatarEditSaves ? tagSave : avatarEdit
                    if avatarEditSaves {
                        await publications.release(failing: true)
                    } else {
                        await uploads.release(failing: true)
                    }
                    do {
                        _ = try await failedSave.value
                        XCTFail("Expected the first save to fail, \(message)")
                    } catch {}
                    await stub.release(request: 1)
                    await waitUntil("\(message): the dropped refresh finishes") { !manager.isLoadingProfile }

                    XCTAssertFalse(manager.isProfileSetupPending, "No profile setup starts while the other save runs, \(message)")
                    XCTAssertEqual(manager.profile?.tags, ["friend", "work"], "Nor is the profile cleared under it, \(message)")
                    XCTAssertEqual(manager.cachedName, "Alice", message)
                    var requests = await stub.requests
                    XCTAssertEqual(requests.count, 2, "Nothing is read again while a save is in flight, \(message)")

                    if avatarEditSaves {
                        await uploads.release()
                        let isSaved = try await avatarEdit.value
                        XCTAssertTrue(isSaved, message)
                        XCTAssertEqual(manager.profile?.tags, ["friend", "work"], message)
                        XCTAssertEqual(manager.profile?.imageUrl, uploadedAvatarUri, message)
                    } else {
                        await publications.release()
                        let isSaved = try await tagSave.value
                        XCTAssertTrue(isSaved, message)
                        XCTAssertEqual(manager.profile?.tags, ["friend"], message)
                    }
                    XCTAssertFalse(manager.isProfileSetupPending, message)
                    XCTAssertFalse(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"), message)
                    await waitUntil("\(message): no read runs") { !manager.isLoadingProfile }
                    requests = await stub.requests
                    XCTAssertEqual(requests.count, 2, "A published profile makes the dropped refresh moot, \(message)")
                }
            }
        }
    }

    /// Two overlapping saves that both fail leave the reused profile unchecked unless the refresh the first one dropped
    /// runs again. It runs once, after the last save in flight has failed, whichever save fails first.
    @MainActor
    func testOverlappingProfileSavesThatBothFailRerunTheDroppedRefreshOnceAfterTheLast() async {
        let avatar = makeAvatarImage()
        for tagSaveFailsFirst in [true, false] {
            let message = tagSaveFailsFirst ? "the tag save fails first" : "the avatar edit fails first"
            await withRestoredProfileDefaults(case: message) {
                try await withStoredSessionSecret {
                    let stub = RemoteProfileStub(caseName: message)
                    let publications = ProfilePublications()
                    let uploads = AvatarUploads()
                    let manager = try await makeManagerAdoptingARemovedRingProfile(stub: stub, publications: publications, uploads: uploads)
                    await stub.setHoldsRequests(false)

                    await publications.hold()
                    let tagSave = Task {
                        try await manager.saveProfile(name: "Alice", bio: "bio", links: [], tags: ["friend"])
                    }
                    await publications.waitUntilHeld(1)
                    await uploads.hold()
                    let avatarEdit = Task {
                        try await manager.saveProfile(
                            name: "Alice",
                            bio: "bio",
                            links: [],
                            tags: ["friend", "work"],
                            avatarImage: avatar,
                            baseRevision: "r1"
                        )
                    }
                    await uploads.waitUntilHeld(1)

                    let saves = tagSaveFailsFirst ? [tagSave, avatarEdit] : [avatarEdit, tagSave]
                    let failFirst: () async -> Void = tagSaveFailsFirst
                        ? { await publications.release(failing: true) }
                        : { await uploads.release(failing: true) }
                    let failLast: () async -> Void = tagSaveFailsFirst
                        ? { await uploads.release(failing: true) }
                        : { await publications.release(failing: true) }

                    await failFirst()
                    do {
                        _ = try await saves[0].value
                        XCTFail("Expected the first save to fail, \(message)")
                    } catch {}
                    await stub.release(request: 1)
                    await waitUntil("\(message): the dropped refresh finishes") { !manager.isLoadingProfile }
                    var requests = await stub.requests
                    XCTAssertEqual(requests.count, 2, "Nothing is read again while the other save runs, \(message)")
                    XCTAssertFalse(manager.isProfileSetupPending, message)

                    await failLast()
                    do {
                        _ = try await saves[1].value
                        XCTFail("Expected the last save to fail, \(message)")
                    } catch {}
                    await waitUntil("\(message): the refresh that runs again starts profile setup") { manager.isProfileSetupPending }
                    await waitUntil("\(message): the refresh that runs again finishes") { !manager.isLoadingProfile }

                    XCTAssertNil(manager.profile, message)
                    XCTAssertTrue(UserDefaults.standard.bool(forKey: "pubky_profile_setup_pending"), message)
                    requests = await stub.requests
                    XCTAssertEqual(requests, [ringKeyA, ringKeyA, ringKeyA], "The dropped refresh runs again exactly once, \(message)")
                }
            }
        }
    }

    // MARK: - Cached profile preview

    @MainActor
    func testProfileLoadDuringStartupDoesNotWaitForPrivateRecovery() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
            let expected = makeProfile(publicKey: publicKey, name: "Saved identity")
            let manager = PubkyProfileManager(remoteProfileResolver: { key in
                XCTAssertEqual(key, publicKey)
                return expected
            })
            let startupStarted = expectation(description: "startup restoration started")
            let recoveryRequested = expectation(description: "private recovery requested")
            let recoveryStarted = expectation(description: "private recovery started")
            let loadRequested = expectation(description: "profile load requested")
            let loadFinished = expectation(description: "profile load finished")
            let (startupGate, finishStartup) = AsyncStream<Void>.makeStream()
            let (recoveryGate, finishRecovery) = AsyncStream<Void>.makeStream()
            defer {
                finishStartup.finish()
                finishRecovery.finish()
            }
            let startup = Task {
                await manager.initialize {
                    startupStarted.fulfill()
                    for await _ in startupGate {}
                    return .restorationDeferred
                }
            }
            await fulfillment(of: [startupStarted], timeout: 3)
            let recovery = Task {
                recoveryRequested.fulfill()
                await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                    recoveryStarted.fulfill()
                    for await _ in recoveryGate {}
                    return .restorationDeferred
                }
            }
            let load = Task {
                loadRequested.fulfill()
                await manager.loadProfile()
                loadFinished.fulfill()
            }
            await fulfillment(of: [recoveryRequested, loadRequested], timeout: 3)
            XCTAssertFalse(manager.isInitialized)
            XCTAssertNil(manager.profileForDisplay)

            finishStartup.finish()
            await fulfillment(of: [recoveryStarted, loadFinished], timeout: 3)
            XCTAssertTrue(manager.isRestoringSession)
            XCTAssertEqual(manager.profileForDisplay?.name, expected.name)
            XCTAssertEqual(manager.publicKeyForDisplay, publicKey)
            XCTAssertNil(manager.profile)
            XCTAssertNil(manager.currentSession)

            finishRecovery.finish()
            await startup.value
            await recovery.value
            await load.value
        }
    }

    @MainActor
    func testSavedIdentityLoadsPublicProfileWhilePrivateStateIsBusy() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
            try Keychain.upsert(key: .paykitSession, data: Data("saved-session".utf8))
            let expected = makeProfile(publicKey: publicKey, name: "Saved identity")
            let manager = PubkyProfileManager(
                remoteProfileResolver: { key in
                    XCTAssertEqual(key, publicKey)
                    return expected
                },
                profilePublisher: { _, _ in XCTFail("A display identity cannot publish") }
            )

            await manager.initialize {
                throw PubkyError.ConcurrentUpdate(reason: "Pending write")
            }
            await manager.loadProfile()
            XCTAssertEqual(manager.profileForDisplay?.publicKey, publicKey)
            XCTAssertEqual(manager.profileForDisplay?.name, expected.name)
            XCTAssertEqual(manager.publicKeyForDisplay, publicKey)
            XCTAssertNil(manager.profile)
            XCTAssertFalse(manager.isAuthenticated)
            XCTAssertNil(manager.currentSession)
            XCTAssertNil(manager.publicKey)
            XCTAssertEqual(manager.authState, .idle)
            let saved = try await manager.saveProfile(name: "Not published", bio: "", links: [])
            XCTAssertFalse(saved)
            XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "saved-session")
            XCTAssertEqual(try Keychain.loadString(key: .pubkySecretKey), secret)

            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restored(publicKey: publicKey) }
            await manager.loadProfile()
            await waitUntil("the authenticated profile loads") { manager.profile != nil }
            XCTAssertTrue(manager.isAuthenticated)
            XCTAssertEqual(manager.currentSession?.publicKey, publicKey)
            XCTAssertEqual(manager.profile?.publicKey, publicKey)
        }
    }

    @MainActor
    func testRecoveryKeepsReadOnlyProfileWhenAuthenticatedFetchFails() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
            let expected = makeProfile(publicKey: publicKey, name: "Saved identity")
            let stub = RemoteProfileStub(profiles: [publicKey: expected])
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            await manager.initialize { .restorationDeferred }
            await manager.loadProfile()
            await stub.setProfile(nil, for: publicKey)

            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restored(publicKey: publicKey) }
            await stub.waitForRequests(2)
            await waitUntil("the authenticated fetch fails") { !manager.isLoadingProfile }
            XCTAssertEqual(manager.currentSession?.publicKey, publicKey)
            XCTAssertNil(manager.profile, "A public display must not become an authenticated profile")
            XCTAssertEqual(manager.profileForDisplay?.name, expected.name)
            XCTAssertEqual(manager.publicKeyForDisplay, publicKey)

            try await manager.signOut(performSessionCleanup: {})
            XCTAssertNil(manager.profileForDisplay)
            XCTAssertNil(manager.publicKeyForDisplay)
        }
    }

    @MainActor
    func testFailedSignOutKeepsReadOnlyProfileDisplayed() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
            let expected = makeProfile(publicKey: publicKey, name: "Saved identity")
            let manager = PubkyProfileManager(remoteProfileResolver: { _ in expected })
            await manager.initialize { .restorationDeferred }
            await manager.loadProfile()

            let started = expectation(description: "disconnect started")
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            defer { continuation.finish() }
            let disconnect = Task {
                try await manager.signOut {
                    started.fulfill()
                    for await _ in stream {}
                    throw PubkyServiceError.sessionNotActive
                }
            }
            await fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(manager.profileForDisplay?.name, expected.name)
            XCTAssertEqual(manager.publicKeyForDisplay, publicKey)
            XCTAssertNil(manager.currentSession)

            continuation.finish()
            await XCTAssertThrowsErrorAsync { try await disconnect.value }
            XCTAssertEqual(manager.profileForDisplay?.name, expected.name)
            XCTAssertEqual(manager.publicKeyForDisplay, publicKey)
            XCTAssertNil(manager.profile)
            XCTAssertNil(manager.currentSession)
            XCTAssertEqual(try Keychain.loadString(key: .pubkySecretKey), secret)

            try await manager.signOut(performSessionCleanup: {})
            XCTAssertNil(manager.profileForDisplay)
            XCTAssertNil(manager.publicKeyForDisplay)
        }
    }

    @MainActor
    func testFailedSignOutDoesNotRestoreReadOnlyProfileAcrossIdentityChanges() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            let otherSecret = String(repeating: "02", count: 32)
            let otherPublicKey = try PubkyProfileManager.publicKeyFromSecretKey(otherSecret)
            for changeBeforeDisconnect in [false, true] {
                AdoptedPubkyReference.current = nil
                try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
                let expected = makeProfile(publicKey: publicKey, name: "Saved identity")
                let manager = PubkyProfileManager(remoteProfileResolver: { _ in expected })
                await manager.initialize { .restorationDeferred }
                await manager.loadProfile()
                let changeIdentity = {
                    _ = try await manager.adoptRingIdentity(
                        pubky: otherPublicKey,
                        loadSecret: { _, _ in otherSecret },
                        signIn: { _ in },
                        fetchProfile: { _ in nil }
                    )
                }
                if changeBeforeDisconnect {
                    try await changeIdentity()
                }

                let started = expectation(description: "disconnect started")
                let (stream, continuation) = AsyncStream<Void>.makeStream()
                defer { continuation.finish() }
                let disconnect = Task {
                    try await manager.signOut {
                        started.fulfill()
                        for await _ in stream {}
                        throw PubkyServiceError.sessionNotActive
                    }
                }
                await fulfillment(of: [started], timeout: 2)
                if !changeBeforeDisconnect {
                    try await changeIdentity()
                }
                XCTAssertNil(manager.profileForDisplay)
                continuation.finish()
                await XCTAssertThrowsErrorAsync { try await disconnect.value }
                XCTAssertNil(manager.profileForDisplay)
                XCTAssertEqual(manager.publicKeyForDisplay, otherPublicKey)

                await manager.initialize { .restorationDeferred }
                XCTAssertNil(manager.profileForDisplay)
                XCTAssertNil(manager.publicKeyForDisplay)
            }
        }
    }

    @MainActor
    func testRecoveryDiscardsReadOnlyProfileForDifferentIdentity() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
            let stub = RemoteProfileStub(profiles: [publicKey: makeProfile(publicKey: publicKey, name: "Saved identity")])
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            await manager.initialize { .restorationDeferred }
            await manager.loadProfile()
            XCTAssertNotNil(manager.profileForDisplay)

            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restored(publicKey: ringKeyB) }
            await stub.waitForRequests(2)
            await waitUntil("the new identity fetch fails") { !manager.isLoadingProfile }
            XCTAssertNil(manager.profileForDisplay)
            XCTAssertEqual(manager.publicKeyForDisplay, ringKeyB)
        }
    }

    @MainActor
    func testReadOnlyProfileRequiresValidCredentialsAndMatchingCacheOwner() async throws {
        try await withEmptyIdentityStorage {
            let defaults = UserDefaults.standard
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            defaults.set("Cached profile", forKey: "pubky_profile_name")
            for (credential, owner, showsPreview) in [
                ("", publicKey, false),
                ("invalid", publicKey, false),
                (secret, ringKeyB, false),
                (secret, publicKey, true),
            ] {
                try Keychain.upsert(key: .pubkySecretKey, data: Data(credential.utf8))
                defaults.set(owner, forKey: "pubky_profile_owner")
                let manager = PubkyProfileManager(remoteProfileResolver: { _ in throw PubkyServiceError.profileNotFound })
                await manager.initialize { .restorationDeferred }
                await manager.loadProfile()
                XCTAssertEqual(manager.cachedProfilePreview != nil, showsPreview)
                XCTAssertNil(manager.profile)
                XCTAssertFalse(manager.isAuthenticated)
            }
        }
    }

    @MainActor
    func testAuthenticationFailureClearsReadOnlyProfileWithoutDeletingCredentials() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
            let expected = makeProfile(publicKey: publicKey, name: "Saved identity")
            let manager = PubkyProfileManager(remoteProfileResolver: { _ in expected })
            await manager.initialize { .restorationDeferred }
            await manager.loadProfile()
            XCTAssertNotNil(manager.profileForDisplay)

            await manager.initialize { .restorationFailed }
            await manager.loadProfile()
            XCTAssertNil(manager.profileForDisplay)
            XCTAssertNil(manager.publicKeyForDisplay)
            XCTAssertTrue(manager.sessionRestorationFailed)
            XCTAssertEqual(try Keychain.loadString(key: .pubkySecretKey), secret)
        }
    }

    @MainActor
    func testReadOnlyProfileReadSurvivesDeferredRetryButNotIdentityChange() async throws {
        try await withEmptyIdentityStorage {
            let secret = String(repeating: "01", count: 32)
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
            for endSession in [false, true] {
                try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
                let expected = makeProfile(publicKey: publicKey, name: "Saved identity")
                let stub = RemoteProfileStub(profiles: [publicKey: expected])
                await stub.setHoldsRequests(true)
                let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
                await manager.initialize { .restorationDeferred }
                let read = Task { await manager.loadProfile() }
                await stub.waitForRequests(1)
                if endSession {
                    try await manager.signOut(performSessionCleanup: {})
                } else {
                    await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationDeferred }
                }
                await stub.release(request: 0)
                await read.value
                XCTAssertEqual(manager.profileForDisplay?.publicKey, endSession ? nil : publicKey)
                XCTAssertNil(manager.profile)
                XCTAssertNil(manager.currentSession)
            }
        }
    }

    @MainActor
    func testCachedProfilePreviewShowsOnlyForThePubkyItWasCachedFor() async {
        await withRestoredProfileDefaults {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            manager.publicKey = ringKeyA
            await manager.loadProfile()
            manager.isInitialized = true

            XCTAssertEqual(manager.cachedProfilePreview?.name, "Alice")
            manager.publicKey = bareRingKeyA
            XCTAssertEqual(manager.cachedProfilePreview?.name, "Alice", "The owner matches either key form")
            manager.publicKey = ringKeyB
            XCTAssertNil(manager.cachedProfilePreview, "Another pubky never shows this pubky's name")
            XCTAssertEqual(manager.cachedName, "Alice")

            let relaunched = PubkyProfileManager()
            relaunched.publicKey = ringKeyA
            XCTAssertNil(relaunched.cachedProfilePreview, "Nothing shows before initialization completes")
            relaunched.isInitialized = true
            XCTAssertEqual(relaunched.cachedProfilePreview?.name, "Alice", "The owner persists across launches")

            manager.clearAuthenticatedStateForTesting()
            XCTAssertNil(UserDefaults.standard.string(forKey: "pubky_profile_owner"))
        }
    }

    @MainActor
    func testCachedNameWithoutAnOwnerShowsNoPreviewUntilALoadRecordsOne() async {
        await withRestoredProfileDefaults {
            // Builds before the owner was stored cached only the name and avatar.
            UserDefaults.standard.set("Legacy", forKey: "pubky_profile_name")
            UserDefaults.standard.removeObject(forKey: "pubky_profile_owner")
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            manager.publicKey = ringKeyA
            manager.isInitialized = true

            XCTAssertEqual(manager.cachedName, "Legacy")
            XCTAssertNil(manager.cachedProfilePreview)

            await manager.loadProfile()
            XCTAssertEqual(manager.cachedProfilePreview?.name, "Alice")
            XCTAssertEqual(UserDefaults.standard.string(forKey: "pubky_profile_owner"), ringKeyA)
        }
    }

    // MARK: - Pubky Ring choice rows

    @MainActor
    func testRingIdentityProfilesKeepFoundProfilesAndRetryMissesOnlyAfterForeground() async {
        let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
        let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })

        await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB])
        XCTAssertEqual(manager.ringIdentityProfiles[ringKeyA]?.name, "Alice")
        XCTAssertNil(manager.ringIdentityProfiles[ringKeyB])

        await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB])
        let requestsAfterRevisit = await stub.requests
        XCTAssertEqual(requestsAfterRevisit.sorted(), [ringKeyA, ringKeyB].sorted(), "Neither a found profile nor a miss is looked up again")

        manager.forgetRingIdentityMisses()
        await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB])
        let requestsAfterForeground = await stub.requests
        XCTAssertEqual(requestsAfterForeground.count, 3)
        XCTAssertEqual(requestsAfterForeground.last, ringKeyB)
        XCTAssertEqual(manager.ringIdentityProfiles[ringKeyA]?.name, "Alice")
    }

    @MainActor
    func testRingIdentityLookupsInFlightAreNotStartedTwice() async {
        let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], holdsRequests: true)
        let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })

        let first = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
        await stub.waitForRequests(1)
        // The second load waits on the lookup it joins, so the request is released behind it.
        let release = Task { await stub.release(request: 0) }
        await manager.loadRingIdentityProfiles([bareRingKeyA, ringKeyA])

        await release.value
        await first.value
        let requests = await stub.requests
        XCTAssertEqual(requests, [ringKeyA])
        XCTAssertEqual(manager.ringIdentityProfiles[ringKeyA]?.name, "Alice")
    }

    @MainActor
    func testRingIdentityLookupKeepsRunningWhileAnotherLoadStillWantsIt() async throws {
        let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], holdsRequests: true)
        let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
        let first = Task { await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB]) }
        await stub.waitForRequests(2)
        // Its own row's request shows the second load has also joined the shared row's lookup.
        let second = Task { await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyC]) }
        await stub.waitForRequests(3)

        first.cancel()
        await waitUntil("only the first load's own row leaves") { manager.ringIdentityLookupsInFlight == [ringKeyA, ringKeyC] }

        let requests = await stub.requests
        let sharedRequest = try XCTUnwrap(requests.firstIndex(of: ringKeyA))
        await stub.release(request: sharedRequest)
        await waitUntil("the shared row's result is recorded") { manager.ringIdentityProfiles[ringKeyA] != nil }
        XCTAssertEqual(manager.ringIdentityProfiles[ringKeyA]?.name, "Alice")
        XCTAssertEqual(manager.ringIdentityLookupsInFlight, [ringKeyC])

        second.cancel()
        for index in requests.indices where index != sharedRequest {
            await stub.release(request: index)
        }
        await first.value
        await second.value
        let cancelledRequests = await stub.cancelledRequests
        XCTAssertEqual(cancelledRequests, Set(requests.indices.filter { $0 != sharedRequest }), "Only rows no load still wants stop")
        XCTAssertTrue(manager.ringIdentityLookupsInFlight.isEmpty)
    }

    @MainActor
    func testRingIdentityLookupStopsOnceEveryLoadWantingItIsCancelled() async {
        let stub = RemoteProfileStub(holdsRequests: true)
        let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
        let first = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
        await stub.waitForRequests(1)
        let second = Task { await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB]) }
        await stub.waitForRequests(2)

        first.cancel()
        second.cancel()
        await waitUntil("the shared row leaves once no load wants it") { manager.ringIdentityLookupsInFlight.isEmpty }

        await stub.release(request: 0)
        await stub.release(request: 1)
        await first.value
        await second.value
        let requests = await stub.requests
        let cancelledRequests = await stub.cancelledRequests
        XCTAssertEqual(requests, [ringKeyA, ringKeyB], "The second load joined the shared row instead of looking it up again")
        XCTAssertEqual(cancelledRequests, [0, 1])
    }

    @MainActor
    func testCancelledRingIdentityLookupRecordsNoMissAndIsNotReused() async {
        let stub = RemoteProfileStub(holdsRequests: true)
        let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })

        let abandoned = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
        await stub.waitForRequests(1)
        abandoned.cancel()
        await stub.release(request: 0)
        await abandoned.value

        let replacedAbandoned = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
        await stub.waitForRequests(2)
        replacedAbandoned.cancel()
        let current = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
        await stub.waitForRequests(3)

        await stub.setProfile(makeProfile(publicKey: ringKeyA, name: "Alice"), for: ringKeyA)
        await stub.release(request: 1)
        await replacedAbandoned.value
        XCTAssertNil(manager.ringIdentityProfiles[ringKeyA], "A replaced lookup's result is dropped")
        await stub.release(request: 2)
        await current.value
        XCTAssertEqual(manager.ringIdentityProfiles[ringKeyA]?.name, "Alice")
    }

    @MainActor
    func testRingIdentityLookupsInFlightListEachRowUntilItsLookupFinishes() async throws {
        let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], holdsRequests: true)
        await stub.makeUnreachable(ringKeyC)
        let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
        let rows = Task { await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB, bareRingKeyC]) }
        await stub.waitForRequests(3)
        var running: Set = [ringKeyA, ringKeyB, ringKeyC]
        XCTAssertEqual(manager.ringIdentityLookupsInFlight, running, "Rows are listed under the normalized pubky")

        // A found profile, a miss and an offline error each end only their own row's lookup.
        let requests = await stub.requests
        for key in [ringKeyA, ringKeyB, ringKeyC] {
            try await stub.release(request: XCTUnwrap(requests.firstIndex(of: key)))
            running.remove(key)
            await waitUntil("only the finished row leaves the in-flight set") { manager.ringIdentityLookupsInFlight == running }
        }
        await rows.value
        XCTAssertTrue(manager.ringIdentityLookupsInFlight.isEmpty)
        XCTAssertEqual(manager.ringIdentityProfiles[ringKeyA]?.name, "Alice")
    }

    @MainActor
    func testStoppedRingIdentityLookupLeavesTheInFlightSetAndAReplacedOneKeepsTheNewerListed() async {
        let stub = RemoteProfileStub(holdsRequests: true)
        let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })

        let abandoned = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
        await stub.waitForRequests(1)
        abandoned.cancel()
        await waitUntil("the stopped row leaves before its lookup ends") { manager.ringIdentityLookupsInFlight.isEmpty }

        let current = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
        await stub.waitForRequests(2)
        XCTAssertEqual(manager.ringIdentityLookupsInFlight, [ringKeyA])
        await stub.release(request: 0)
        await abandoned.value
        XCTAssertEqual(manager.ringIdentityLookupsInFlight, [ringKeyA], "A replaced lookup ending leaves the newer one listed")

        await stub.release(request: 1)
        await current.value
        XCTAssertTrue(manager.ringIdentityLookupsInFlight.isEmpty)
    }

    /// Automatic recovery also clears the authenticated state while nothing is signed in, which must keep the choice rows.
    @MainActor
    func testSignOutDropsRingIdentityProfilesAndLookupsButRecoveryWhileSignedOutKeepsThem() async {
        let savedReference = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = savedReference }
        let cases: [(name: String, keepsRows: Bool, clear: @MainActor (PubkyProfileManager) async -> Void)] = [
            ("sign-out", false, { manager in
                manager.publicKey = ringKeyA
                manager.clearAuthenticatedStateForTesting()
            }),
            ("automatic recovery while signed out", true, { manager in
                for result in [PubkyProfileManager.SessionInitializationResult.noSession, .restorationFailed, .restorationDeferred] {
                    await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { result }
                }
            }),
        ]
        for testCase in cases {
            AdoptedPubkyReference.current = nil
            await withRestoredProfileDefaults {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], caseName: testCase.name)
                let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
                await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB])
                await stub.setHoldsRequests(true)
                let inFlight = Task { await manager.loadRingIdentityProfiles([bareRingKeyC]) }
                await stub.waitForRequests(3)
                XCTAssertEqual(manager.ringIdentityLookupsInFlight, [ringKeyC], testCase.name)

                await testCase.clear(manager)
                XCTAssertNil(manager.publicKey, testCase.name)
                XCTAssertEqual(
                    manager.ringIdentityLookupsInFlight,
                    testCase.keepsRows ? [ringKeyC] : [],
                    "\(testCase.name): a dropped row lookup leaves before its task ends"
                )
                await stub.setProfile(makeProfile(publicKey: ringKeyC, name: "Carol"), for: ringKeyC)
                await stub.release(request: 2)
                await inFlight.value
                let cancelledRequests = await stub.cancelledRequests
                XCTAssertEqual(cancelledRequests, testCase.keepsRows ? [] : [2], "\(testCase.name): only a dropped row lookup stops")
                XCTAssertEqual(
                    manager.ringIdentityProfiles.mapValues(\.name),
                    testCase.keepsRows ? [ringKeyA: "Alice", ringKeyC: "Carol"] : [:],
                    testCase.name
                )
                XCTAssertEqual(manager.ringIdentityLookupsInFlight, [], testCase.name)

                await stub.setHoldsRequests(false)
                await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB, bareRingKeyC])
                let requests = await stub.requests
                XCTAssertEqual(
                    requests.count,
                    testCase.keepsRows ? 3 : 6,
                    "\(testCase.name): found profiles and misses are forgotten together or kept together"
                )
            }
        }
    }

    @MainActor
    func testRingAdoptionReusesTheFoundRowProfileWhateverFormTheAdoptedKeyTakesAndClearsTheRows() async {
        // Rows are cached under the normalized pubky.
        for (name, adoptedKey) in [("prefixed key", ringKeyA), ("bare key", bareRingKeyA)] {
            await withRestoredProfileDefaults(case: name) {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], caseName: name)
                let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
                await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB])
                // Held from here on, so adoption only returns if it reads nothing remote itself.
                await stub.setHoldsRequests(true)

                let adopted = try await manager.completeRingAdoptionForTesting(publicKey: adoptedKey)

                XCTAssertEqual(adopted?.name, "Alice", name)
                XCTAssertEqual(manager.profile?.name, "Alice", name)
                XCTAssertEqual(manager.cachedName, "Alice", name)
                XCTAssertEqual(manager.publicKey, adoptedKey, name)
                XCTAssertEqual(manager.authState, .authenticated, name)
                XCTAssertFalse(manager.isProfileSetupPending, name)
                XCTAssertTrue(manager.ringIdentityProfiles.isEmpty, name)

                await stub.waitForRequests(3)
                await stub.release(request: 2)
                await waitUntil("\(name): the background refresh finishes") { !manager.isLoadingProfile }
                let requests = await stub.requests
                XCTAssertEqual(Set(requests.prefix(2)), [ringKeyA, ringKeyB], name)
                XCTAssertEqual(requests.dropFirst(2), [adoptedKey], "\(name): only the background refresh reads the row's profile again")
            }
        }
    }

    /// Only a definitive not-found undoes the reused row profile and starts profile setup; an offline refresh keeps it.
    @MainActor
    func testRingAdoptionRefreshOfAReusedRowProfile() async {
        let renamed = makeProfile(publicKey: ringKeyA, name: "Alice Renamed")
        let cases: [(name: String, change: (RemoteProfileStub) async -> Void, expectedName: String?)] = [
            ("renamed", { await $0.setProfile(renamed, for: ringKeyA) }, "Alice Renamed"),
            ("removed", { await $0.setProfile(nil, for: ringKeyA) }, nil),
            ("offline", { await $0.makeUnreachable(ringKeyA) }, "Alice"),
        ]
        for testCase in cases {
            await withRestoredProfileDefaults(case: testCase.name) {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], caseName: testCase.name)
                let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
                await manager.loadRingIdentityProfiles([bareRingKeyA])
                await testCase.change(stub)

                let adopted = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA)
                XCTAssertEqual(adopted?.name, "Alice", "\(testCase.name): adoption reuses the row profile found earlier")
                await stub.waitForRequests(2)
                await waitUntil("\(testCase.name): the background refresh finishes") { !manager.isLoadingProfile }

                let defaults = UserDefaults.standard
                let setupPending = testCase.expectedName == nil
                XCTAssertEqual(manager.profile?.name, testCase.expectedName, testCase.name)
                XCTAssertEqual(manager.cachedName, testCase.expectedName, testCase.name)
                XCTAssertEqual(defaults.string(forKey: "pubky_profile_name"), testCase.expectedName, testCase.name)
                XCTAssertEqual(defaults.string(forKey: "pubky_profile_owner"), setupPending ? nil : ringKeyA, testCase.name)
                XCTAssertEqual(manager.isProfileSetupPending, setupPending, testCase.name)
                XCTAssertEqual(defaults.bool(forKey: "pubky_profile_setup_pending"), setupPending, testCase.name)
                XCTAssertEqual(manager.publicKey, ringKeyA, testCase.name)
                XCTAssertEqual(manager.authState, .authenticated, testCase.name)
            }
        }
    }

    @MainActor
    func testRingAdoptionRefreshDropsANotFoundOnceTheIdentityChanged() async throws {
        try await withRestoredProfileDefaults {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            await manager.loadRingIdentityProfiles([bareRingKeyA])
            await stub.setProfile(nil, for: ringKeyA)
            await stub.setHoldsRequests(true)

            _ = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA)
            await stub.waitForRequests(2)
            manager.clearAuthenticatedStateForTesting()
            await stub.release(request: 1)
            await waitUntil("the background refresh finishes") { !manager.isLoadingProfile }

            XCTAssertFalse(manager.isProfileSetupPending, "A refresh for an identity no longer in use decides nothing")
        }
    }

    @MainActor
    func testDestinationAfterAdoptingAReusedRowFollowsItsRefreshedProfile() async throws {
        for profileWasRemoved in [true, false] {
            try await withRestoredProfileDefaults {
                let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")])
                let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
                await manager.loadRingIdentityProfiles([bareRingKeyA])
                if profileWasRemoved {
                    await stub.setProfile(nil, for: ringKeyA)
                }

                let adopted = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA)
                XCTAssertNotNil(adopted)
                await stub.waitForRequests(2)
                await waitUntil("the refresh of the reused row profile finishes") { !manager.isLoadingProfile }
                XCTAssertEqual(manager.isProfileSetupPending, profileWasRemoved)

                let destination = PubkyChoiceView.destinationAfterAdoption(pubkyProfile: manager)
                if profileWasRemoved {
                    XCTAssertNil(destination, "Create Profile is already open for a profile that is gone")
                } else {
                    XCTAssertEqual(destination, .profile)
                }
            }
        }
    }

    @MainActor
    func testASignInFromTheProfileEndsTheTurnOfAShopThatWaited() async throws {
        let ring = FakeRing()
        let shops = ring.approval()
        try? await shops.signIn(
            link: shopTestAuthUrl(), pubky: ring.pubky, choice: .init(accountName: "Shop"), isLockedSince: { true }
        ) { throw CancellationError() }
        XCTAssertNotNil(try ring.state())

        // No Pubky Ring secret is stored under test, so signing in fails.
        _ = try? await PubkyChoiceView.adoptRingIdentity(bareRingKeyA, pubkyProfile: PubkyProfileManager(), shops: shops) {}

        XCTAssertNil(try ring.state())
    }

    @MainActor
    func testAdoptingStopsOnlyTheOtherRowLookupsAndAFailedAdoptReloadsTheRows() async {
        let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], holdsRequests: true)
        let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
        let rows = Task { await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB]) }
        await stub.waitForRequests(2)

        var rowReloads = 0
        do {
            // No Pubky Ring secret is stored under test, so signing in fails.
            _ = try await PubkyChoiceView.adoptRingIdentity(bareRingKeyA, pubkyProfile: manager) { rowReloads += 1 }
            XCTFail("Expected adopting without a Pubky Ring key to fail")
        } catch {}
        XCTAssertEqual(rowReloads, 1, "A failed adopt reloads the rows")
        XCTAssertEqual(manager.ringIdentityLookupsInFlight, [ringKeyA], "The other row leaves before its lookup ends; the tapped row stays")

        await stub.release(request: 0)
        await stub.release(request: 1)
        await rows.value
        let requests = await stub.requests
        let cancelledRequests = await stub.cancelledRequests
        XCTAssertEqual(cancelledRequests, Set(requests.indices.filter { requests[$0] == ringKeyB }), "Only the other row's lookup stops")
        XCTAssertEqual(manager.ringIdentityProfiles[ringKeyA]?.name, "Alice", "The tapped row's lookup still lands")
        XCTAssertTrue(manager.ringIdentityLookupsInFlight.isEmpty)

        await stub.setHoldsRequests(false)
        await stub.setProfile(makeProfile(publicKey: ringKeyB, name: "Bob"), for: ringKeyB)
        await manager.loadRingIdentityProfiles([bareRingKeyA, bareRingKeyB])
        let reloadRequests = await stub.requests
        XCTAssertEqual(reloadRequests.count, 3)
        XCTAssertEqual(reloadRequests.last, ringKeyB, "The stopped row recorded no miss, so reloading looks it up again")
        XCTAssertEqual(manager.ringIdentityProfiles[ringKeyB]?.name, "Bob")
    }

    @MainActor
    func testRingAdoptionAfterARowMissStillFetchesTheProfile() async throws {
        try await withRestoredProfileDefaults {
            // A row miss can mean offline, so it never stands in for the fetch that decides profile setup.
            let stub = RemoteProfileStub()
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            await manager.loadRingIdentityProfiles([bareRingKeyB])
            await stub.setProfile(makeProfile(publicKey: ringKeyB, name: "Bob"), for: ringKeyB)

            let adopted = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyB)

            let requests = await stub.requests
            XCTAssertEqual(requests, [ringKeyB, ringKeyB])
            XCTAssertEqual(adopted?.name, "Bob")
            XCTAssertEqual(manager.profile?.name, "Bob")
            XCTAssertFalse(manager.isProfileSetupPending)
        }
    }

    @MainActor
    func testRingAdoptionFetchesWhenTheRowProfileIsForAnotherKey() async throws {
        try await withRestoredProfileDefaults {
            let stub = RemoteProfileStub(profiles: [ringKeyC: makeProfile(publicKey: ringKeyB, name: "Other")])
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            await manager.loadRingIdentityProfiles([bareRingKeyC])

            _ = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyC)

            let requests = await stub.requests
            XCTAssertEqual(requests, [ringKeyC, ringKeyC])
        }
    }

    @MainActor
    func testRingAdoptionWithoutARowProfileKeepsFetchAndSetupLogic() async throws {
        try await withRestoredProfileDefaults {
            let stub = RemoteProfileStub()
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })

            let adopted = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA)

            let requests = await stub.requests
            XCTAssertEqual(requests, [ringKeyA])
            XCTAssertNil(adopted)
            XCTAssertNil(manager.profile)
            XCTAssertEqual(manager.publicKey, ringKeyA)
            XCTAssertTrue(manager.isProfileSetupPending)
        }
    }

    @MainActor
    func testRingAdoptionWaitsForTheTappedRowLookupAndFetchesOnlyWhenItMisses() async {
        for rowLookupFinds in [true, false] {
            let name = "rowLookupFinds: \(rowLookupFinds)"
            await withRestoredProfileDefaults(case: name) {
                let stub = RemoteProfileStub(holdsRequests: true, caseName: name)
                let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
                let rows = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
                await stub.waitForRequests(1)

                let adoption = Task { try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA) }
                await waitUntil("\(name): adoption reaches the row lookup") { manager.publicKey == ringKeyA }
                if rowLookupFinds {
                    await stub.setProfile(makeProfile(publicKey: ringKeyA, name: "Alice"), for: ringKeyA)
                }
                await stub.release(request: 0)
                await rows.value
                // Adoption reuses a profile the row's lookup found, so a fetch of its own would answer "Alice Refetched". A
                // row miss can mean offline, so then the fresh fetch still decides profile setup.
                await stub.setProfile(makeProfile(publicKey: ringKeyA, name: rowLookupFinds ? "Alice Refetched" : "Alice"), for: ringKeyA)
                // The second request is the background refresh of a reused profile, or adoption's own fetch after a miss.
                // Adoption waits for its own fetch, but must return while that refresh is still held.
                await stub.waitForRequests(2)
                if !rowLookupFinds {
                    await stub.release(request: 1)
                }

                let adopted = try await adoption.value
                XCTAssertEqual(adopted?.name, "Alice", name)
                XCTAssertFalse(manager.isProfileSetupPending, name)
                await stub.release(request: 1)
                await waitUntil("\(name): the background refresh finishes") { !manager.isLoadingProfile }
                let requests = await stub.requests
                XCTAssertEqual(requests, [ringKeyA, ringKeyA], name)
            }
        }
    }

    @MainActor
    func testRingAdoptionDoesNotWaitForAStoppedRowLookup() async throws {
        try await withRestoredProfileDefaults {
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], holdsRequests: true)
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            let rows = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
            await stub.waitForRequests(1)
            rows.cancel()

            let adoption = Task { try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA) }
            await stub.waitForRequests(2)
            await stub.release(request: 1)
            let adopted = try await adoption.value
            XCTAssertEqual(adopted?.name, "Alice")

            await stub.release(request: 0)
            await rows.value
        }
    }

    @MainActor
    func testProfileDestinationKeepsTheChoiceScreenWhileARingAdoptionSignsIn() async throws {
        let savedReference = AdoptedPubkyReference.current
        let keys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]
        let savedCredentials = try keys.map { try Keychain.load(key: $0) }
        defer {
            AdoptedPubkyReference.current = savedReference
            for (key, value) in zip(keys, savedCredentials) {
                if let value {
                    try? Keychain.upsert(key: key, data: value)
                } else {
                    try? Keychain.delete(key: key)
                }
            }
        }
        try await withRestoredProfileDefaults {
            for key in keys {
                try Keychain.delete(key: key)
            }
            AdoptedPubkyReference.current = nil
            UserDefaults.standard.removeObject(forKey: "pubky_profile_name")
            let stub = RemoteProfileStub(profiles: [ringKeyA: makeProfile(publicKey: ringKeyA, name: "Alice")], holdsRequests: true)
            let manager = PubkyProfileManager(remoteProfileResolver: { try await stub.resolve($0) })
            let rows = Task { await manager.loadRingIdentityProfiles([bareRingKeyA]) }
            await stub.waitForRequests(1)
            XCTAssertEqual(ProfileDestinationView.destination(for: manager, hasSeenIntro: true), .pubkyChoice)

            let signInStarted = expectation(description: "Ring sign-in started")
            let (signInGate, openSignIn) = AsyncStream<Void>.makeStream()
            defer { openSignIn.finish() }
            let adoption = Task {
                try await manager.adoptRingIdentity(
                    pubky: bareRingKeyA,
                    loadSecret: { _, _ in String(repeating: "02", count: 32) },
                    signIn: { _ in
                        signInStarted.fulfill()
                        for await _ in signInGate {}
                        throw PubkyServiceError.authFailed("sign-in failed")
                    }
                )
            }
            await fulfillment(of: [signInStarted], timeout: 2)
            await stub.release(request: 0)
            await rows.value

            XCTAssertEqual(manager.ringIdentityProfiles[ringKeyA]?.name, "Alice", "The row lookup lands while sign-in is suspended")
            XCTAssertTrue(manager.hasExistingIdentity, "The adopted reference is written before sign-in finishes")
            XCTAssertTrue(manager.isAdoptingRingIdentity)
            XCTAssertEqual(ProfileDestinationView.destination(for: manager, hasSeenIntro: true), .pubkyChoice)

            openSignIn.finish()
            await XCTAssertThrowsErrorAsync { try await adoption.value }
            XCTAssertFalse(manager.isAdoptingRingIdentity)
            XCTAssertEqual(
                ProfileDestinationView.destination(for: manager, hasSeenIntro: true),
                .pubkyChoice,
                "A failed adopt returns to the choice screen"
            )
        }
    }

    // MARK: - HomegateResponse Decoding

    private typealias HomegateResponse = PubkyProfileManager.HomegateResponse

    func testHomegateResponseDecodesCamelCase() throws {
        let json = """
        {"signupCode":"abc-123","homeserverPubky":"z6MkPubkyTestKey"}
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let response = try JSONDecoder().decode(HomegateResponse.self, from: data)

        XCTAssertEqual(response.signupCode, "abc-123")
        XCTAssertEqual(response.homeserverPubky, "z6MkPubkyTestKey")
    }

    func testHomegateResponseRejectsIncompleteJson() throws {
        let json = """
        {"signupCode":"abc-123"}
        """
        let data = try XCTUnwrap(json.data(using: .utf8))

        XCTAssertThrowsError(try JSONDecoder().decode(HomegateResponse.self, from: data))
    }

    func testHomegateResponseRejectsEmptyJson() throws {
        let json = "{}"
        let data = try XCTUnwrap(json.data(using: .utf8))

        XCTAssertThrowsError(try JSONDecoder().decode(HomegateResponse.self, from: data))
    }

    func testHomegateResponseWithExtraFieldsDecodes() throws {
        let json = """
        {"signupCode":"abc","homeserverPubky":"z6Mk","extra":"ignored"}
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let response = try JSONDecoder().decode(HomegateResponse.self, from: data)

        XCTAssertEqual(response.signupCode, "abc")
        XCTAssertEqual(response.homeserverPubky, "z6Mk")
    }

    // MARK: - Image Resolution

    func testResolvedImageUrlPrefersNewImage() {
        let resolved = PubkyProfileManager.resolvedImageUrl(
            newImageUrl: "pubky://new-avatar",
            existingImageUrl: "pubky://existing-avatar"
        )

        XCTAssertEqual(resolved, "pubky://new-avatar")
    }

    func testResolvedImageUrlFallsBackToExistingImage() {
        let resolved = PubkyProfileManager.resolvedImageUrl(
            newImageUrl: nil,
            existingImageUrl: "pubky://existing-avatar"
        )

        XCTAssertEqual(resolved, "pubky://existing-avatar")
    }

    func testResolvedImageUrlAllowsMissingAvatar() {
        let resolved = PubkyProfileManager.resolvedImageUrl(
            newImageUrl: nil,
            existingImageUrl: nil
        )

        XCTAssertNil(resolved)
    }

    // MARK: - Session backup state

    func testSnapshotSessionBackupStatePrefersLocalSeedOverSessionSecret() throws {
        let store = makeKeychainStore(
            paykitSession: "session-secret",
            pubkySecretKey: "local-secret"
        )

        let snapshot = try PubkyProfileManager.snapshotSessionBackupState { key in
            return store[key.storageKey]
        }

        XCTAssertEqual(snapshot, PubkySessionBackupV1(kind: .localSeed))
    }

    func testSnapshotSessionBackupStateReturnsNilWithoutALocalSeed() throws {
        let store = makeKeychainStore(paykitSession: "session-secret")

        let snapshot = try PubkyProfileManager.snapshotSessionBackupState { key in
            return store[key.storageKey]
        }

        XCTAssertNil(snapshot)
    }

    func testSnapshotSessionBackupStateReturnsNilWhenNoPubkyCredentialsExist() throws {
        let snapshot = try PubkyProfileManager.snapshotSessionBackupState { _ in nil }

        XCTAssertNil(snapshot)
    }

    func testSnapshotSessionBackupStateReturnsNilForAnAdoptedIdentity() throws {
        let store = makeKeychainStore(paykitSession: "session-secret")

        let snapshot = try PubkyProfileManager.snapshotSessionBackupState(
            loadKeychainString: { store[$0.storageKey] },
            adopted: ("app.pubkyring", "ring-pubky")
        )

        XCTAssertNil(snapshot)
    }

    func testHasStoredIdentityCountsAnAdoptedReference() throws {
        XCTAssertTrue(try PubkyProfileManager.hasStoredIdentity(adopted: ("app.pubkyring", "ring-pubky")))
    }

    // MARK: - Active secret key

    func testActiveSecretKeyHexPrefersTheLocalSecret() {
        let store = makeKeychainStore(pubkySecretKey: "local-secret")

        let secretKeyHex = PubkyProfileManager.activeSecretKeyHex(
            loadKeychainString: { store[$0.storageKey] },
            adopted: ("app.pubkyring", "ring-pubky"),
            loadSharedSecret: { _, _ in
                XCTFail("The local secret key must win over an adopted one")
                return "ring-secret"
            }
        )

        XCTAssertEqual(secretKeyHex, "local-secret")
    }

    func testActiveSecretKeyHexFallsBackToTheAdoptedSecret() {
        let secretKeyHex = PubkyProfileManager.activeSecretKeyHex(
            loadKeychainString: { _ in nil },
            adopted: ("app.pubkyring", "ring-pubky"),
            loadSharedSecret: { sourceApp, pubky in
                XCTAssertEqual(sourceApp, "app.pubkyring")
                XCTAssertEqual(pubky, "ring-pubky")
                return "ring-secret"
            }
        )

        XCTAssertEqual(secretKeyHex, "ring-secret")
    }

    func testActiveSecretKeyHexReturnsNilWithoutAnySecret() {
        let secretKeyHex = PubkyProfileManager.activeSecretKeyHex(
            loadKeychainString: { _ in nil },
            adopted: nil,
            loadSharedSecret: { _, _ in
                XCTFail("No adopted reference exists to load a secret for")
                return "ring-secret"
            }
        )

        XCTAssertNil(secretKeyHex)
    }

    func testPrivatePaymentAccessRequiresAMatchingLocalOrAdoptedSecret() throws {
        let secretKeyHex = String(repeating: "01", count: 32)
        let publicKey = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
        let otherSecretKeyHex = String(repeating: "02", count: 32)
        let cases: [(local: String?, shared: String?, expected: Bool)] = [
            (secretKeyHex, nil, true),
            (nil, secretKeyHex, true),
            ("", secretKeyHex, true),
            (nil, nil, false),
            (otherSecretKeyHex, secretKeyHex, false),
            (nil, otherSecretKeyHex, false),
        ]
        for testCase in cases {
            XCTAssertEqual(try PubkyProfileManager.hasPrivatePaymentAccess(
                for: publicKey,
                loadKeychainString: { _ in testCase.local },
                adopted: (SharedPubkyKeychain.ringSourceApp, publicKey),
                loadSharedSecret: { sourceApp, pubky in
                    XCTAssertTrue(testCase.local == nil || testCase.local == "")
                    XCTAssertEqual(sourceApp, SharedPubkyKeychain.ringSourceApp)
                    XCTAssertEqual(pubky, publicKey)
                    return testCase.shared
                }
            ), testCase.expected)
        }
        XCTAssertFalse(try PubkyProfileManager.hasPrivatePaymentAccess(
            for: publicKey, loadKeychainString: { _ in nil }, adopted: nil,
            loadSharedSecret: { _, _ in XCTFail("No adopted identity"); return nil }
        ))
    }

    func testPrivatePaymentAccessPreservesKeyReadErrors() {
        XCTAssertThrowsError(try PubkyProfileManager.hasPrivatePaymentAccess(
            for: "pubky-current",
            loadKeychainString: { _ in throw KeychainError.failedToLoad },
            adopted: (SharedPubkyKeychain.ringSourceApp, "current"),
            loadSharedSecret: { _, _ in XCTFail("An unreadable local key must not fall back"); return nil }
        )) { XCTAssertTrue($0 is KeychainError) }

        XCTAssertThrowsError(try PubkyProfileManager.hasPrivatePaymentAccess(
            for: "pubky-current",
            loadKeychainString: { _ in nil },
            adopted: (SharedPubkyKeychain.ringSourceApp, "current"),
            loadSharedSecret: { _, _ in throw KeychainError.failedToLoad }
        )) { XCTAssertTrue($0 is KeychainError) }
    }

    @MainActor
    func testPrivatePaymentAccessDoesNotTreatInvalidLocalKeysAsMissing() async throws {
        try await withEmptyIdentityStorage {
            let secretKeyHex = String(repeating: "01", count: 32)
            let publicKey = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
            for data in [Data("invalid-key".utf8), Data([0xFF])] {
                try Keychain.upsert(key: .pubkySecretKey, data: data)
                XCTAssertThrowsError(try PubkyProfileManager.hasPrivatePaymentAccess(for: publicKey))
            }
            try Keychain.upsert(key: .pubkySecretKey, data: Data(secretKeyHex.utf8))
            XCTAssertTrue(try PubkyProfileManager.hasPrivatePaymentAccess(for: publicKey))
        }
    }

    func testResolveSessionInitializationRestoresSavedSessionWithoutReSigningIn() async {
        let result = await PubkyProfileManager.resolveSessionInitialization(
            savedSessionSecret: "saved-session",
            storedSecretKeyHex: "local-secret",
            importSession: { secret in
                XCTAssertEqual(secret, "saved-session")
                return "pubky_saved"
            },
            signInWithSecretKey: { _ in
                XCTFail("Expected saved session import to succeed without re-sign-in")
                return "new-session"
            },
            publicKeyFromSecretKey: { _ in
                XCTFail("Public key should not be derived after successful saved-session import")
                return "pubky_unused"
            }
        )

        XCTAssertEqual(result, .restored(publicKey: "pubky_saved"))
    }

    @MainActor
    func testResolveSessionInitializationKeepsSessionOnTemporaryFailure() async {
        let errors: [Error] = [
            PubkyError.ConcurrentUpdate(reason: "Locked"),
            PubkyError.Transport(reason: "Offline"),
            CancellationError(),
        ]
        for error in errors {
            let result = await PubkyProfileManager.resolveSessionInitialization(
                savedSessionSecret: "saved-session",
                storedSecretKeyHex: "local-secret",
                importSession: { _ in throw error },
                signInWithSecretKey: { _ in
                    XCTFail("Temporary failures should retry the saved session")
                    return "unused-session"
                }
            )
            XCTAssertEqual(result, .restorationDeferred)
            let manager = RecoveryProfileManager()
            await manager.initialize { result }
            XCTAssertTrue(manager.isInitialized)
            XCTAssertFalse(manager.sessionRestorationFailed)
            XCTAssertNil(manager.initializationErrorMessage)
            XCTAssertEqual(manager.authState, .idle)

            await manager.initialize { throw error }
            XCTAssertTrue(manager.isInitialized)
            XCTAssertFalse(manager.sessionRestorationFailed)
            XCTAssertNil(manager.initializationErrorMessage)
        }
    }

    func testResolveSessionInitializationDefersTemporarySignInFailure() async {
        let result = await PubkyProfileManager.resolveSessionInitialization(
            savedSessionSecret: nil,
            storedSecretKeyHex: "local-secret",
            importSession: { _ in
                XCTFail("No saved session to import")
                return "unused"
            },
            signInWithSecretKey: { _ in throw PubkyError.Transport(reason: "Offline") }
        )
        XCTAssertEqual(result, .restorationDeferred)
    }

    func testResolveSessionInitializationSignsInWhenOnlySecretKeyExists() async {
        let result = await PubkyProfileManager.resolveSessionInitialization(
            savedSessionSecret: nil,
            storedSecretKeyHex: "local-secret",
            importSession: { _ in
                XCTFail("Re-signed local sessions should not be re-imported")
                return "pubky_unused"
            },
            signInWithSecretKey: { secretKey in
                XCTAssertEqual(secretKey, "local-secret")
                return "new-session"
            },
            publicKeyFromSecretKey: { secretKey in
                XCTAssertEqual(secretKey, "local-secret")
                return "pubky_test"
            }
        )

        XCTAssertEqual(result, .restored(publicKey: "pubky_test"))
    }

    func testResolveSessionInitializationReportsFailedRestorationWhenReSignInFails() async {
        let result = await PubkyProfileManager.resolveSessionInitialization(
            savedSessionSecret: "stale-session",
            storedSecretKeyHex: "local-secret",
            importSession: { _ in
                throw PubkyServiceError.authFailed("stale session")
            },
            signInWithSecretKey: { _ in
                throw PubkyServiceError.authFailed("sign in failed")
            },
            publicKeyFromSecretKey: { _ in
                XCTFail("No public key should be derived when re-sign-in fails")
                return "pubky_unused"
            }
        )

        XCTAssertEqual(result, .restorationFailed)
    }

    func testResolveSessionInitializationReturnsNoSessionWhenNoCredentialsExist() async {
        let result = await PubkyProfileManager.resolveSessionInitialization(
            savedSessionSecret: nil,
            storedSecretKeyHex: nil,
            importSession: { _ in
                XCTFail("No session should be imported without credentials")
                return "pubky_unused"
            },
            signInWithSecretKey: { _ in
                XCTFail("No sign-in should occur without credentials")
                return "unused-session"
            },
            publicKeyFromSecretKey: { _ in
                XCTFail("No public key should be derived without credentials")
                return "pubky_unused"
            }
        )

        XCTAssertEqual(result, .noSession)
    }

    func testRestoreSessionBackupStateClearsCredentialsWhenBackupHasNoPubkyState() async throws {
        var store = makeKeychainStore(
            paykitSession: "stale-session",
            pubkySecretKey: "local-secret"
        )
        var didRemoveSharedRecords = false

        try await PubkyProfileManager.restoreSessionBackupState(
            nil,
            loadKeychainString: { key in
                return store[key.storageKey]
            },
            persistKeychainString: { key, value in
                store[key.storageKey] = value
            },
            deleteKeychainValue: { key in
                store.removeValue(forKey: key.storageKey)
            },
            removeOwnSharedRecords: { didRemoveSharedRecords = true },
            forgetSessionAccess: {},
            signInWithSecretKey: { _ in
                XCTFail("Missing pubky state should not sign in")
                return "unused-session"
            }
        )

        XCTAssertNil(store[KeychainEntryType.paykitSession.storageKey])
        XCTAssertNil(store[KeychainEntryType.pubkySecretKey.storageKey])
        XCTAssertTrue(didRemoveSharedRecords)
    }

    func testRestoreSessionBackupStateClearsCredentialsWhenForgetFailsWithoutBackup() async throws {
        var store = makeKeychainStore(
            paykitSession: "stale-session",
            pubkySecretKey: "stale-local-secret"
        )
        var didRemoveSharedRecords = false

        try await PubkyProfileManager.restoreSessionBackupState(
            nil,
            loadKeychainString: { store[$0.storageKey] },
            persistKeychainString: { store[$0.storageKey] = $1 },
            deleteKeychainValue: { store.removeValue(forKey: $0.storageKey) },
            removeOwnSharedRecords: { didRemoveSharedRecords = true },
            forgetSessionAccess: { throw PubkyServiceError.authFailed("offline") },
            signInWithSecretKey: { _ in
                XCTFail("Missing pubky state should not sign in")
                return "unused-session"
            }
        )

        XCTAssertNil(store[KeychainEntryType.paykitSession.storageKey])
        XCTAssertNil(store[KeychainEntryType.pubkySecretKey.storageKey])
        XCTAssertTrue(didRemoveSharedRecords)
    }

    /// Else a start of the app that is still publishing the former key could do so after its record was removed.
    func testRestoreSessionBackupStateRemovesTheSharedRecordsOnceTheFormerKeyIsGone() async throws {
        for backup in [nil, PubkySessionBackupV1(kind: .localSeed)] {
            var store = makeKeychainStore(
                mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
                paykitSession: "stale-session", pubkySecretKey: "stale-secret"
            )
            var keysAtRemoval: [String?] = []

            try await PubkyProfileManager.restoreSessionBackupState(
                backup,
                loadKeychainString: { store[$0.storageKey] },
                persistKeychainString: { store[$0.storageKey] = $1 },
                deleteKeychainValue: { store.removeValue(forKey: $0.storageKey) },
                removeOwnSharedRecords: { keysAtRemoval.append(store[KeychainEntryType.pubkySecretKey.storageKey]) },
                forgetSessionAccess: { throw PubkyServiceError.authFailed("offline") },
                signInWithSecretKey: { _ in "fresh-session" },
                activateRestoredIdentity: { _ in }
            )

            XCTAssertEqual(keysAtRemoval, [nil], backup == nil ? "no backup" : "from the seed")
        }
    }

    func testRestoreSessionBackupStateRemovesTheSharedRecordsAlsoWhenTheSessionStays() async throws {
        for backup in [nil, PubkySessionBackupV1(kind: .localSeed)] {
            var store = makeKeychainStore(
                mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
                paykitSession: "stale-session", pubkySecretKey: "stale-secret"
            )
            var removals = 0
            do {
                try await PubkyProfileManager.restoreSessionBackupState(
                    backup,
                    loadKeychainString: { store[$0.storageKey] },
                    persistKeychainString: { store[$0.storageKey] = $1 },
                    deleteKeychainValue: { key in
                        guard key.storageKey != KeychainEntryType.paykitSession.storageKey else {
                            throw Bitkit.KeychainError.failedToDelete
                        }
                        store.removeValue(forKey: key.storageKey)
                    },
                    removeOwnSharedRecords: { removals += 1 },
                    forgetSessionAccess: { throw Bitkit.KeychainError.failedToDelete },
                    signInWithSecretKey: { _ in
                        XCTFail("No sign-in beside another profile's session")
                        return "unused-session"
                    },
                    activateRestoredIdentity: { _ in XCTFail("The restored identity isn't in place") }
                )
                XCTFail("Expected the restore to fail")
            } catch {
                XCTAssertTrue(error is Bitkit.KeychainError, "\(error)")
            }
            XCTAssertEqual(removals, 1, backup == nil ? "no backup" : "from the seed")
        }
    }

    func testRestoreSessionBackupStateFailsWhileCredentialsItReplacesStay() async throws {
        let cases: [(backup: PubkySessionBackupV1?, failure: String)] = [
            (nil, "session"), (nil, "secret"), (nil, "shared"),
            (PubkySessionBackupV1(kind: .localSeed), "secret"), (PubkySessionBackupV1(kind: .localSeed), "session"),
            (PubkySessionBackupV1(kind: .localSeed), "shared"), (PubkySessionBackupV1(kind: .localSeed), "replacement"),
        ]
        for (backup, failure) in cases {
            let store = makeKeychainStore(
                mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
                paykitSession: "stale-session", pubkySecretKey: "stale-secret"
            )
            do {
                try await PubkyProfileManager.restoreSessionBackupState(
                    backup,
                    loadKeychainString: { store[$0.storageKey] },
                    persistKeychainString: { _, _ in
                        if failure == "replacement" {
                            throw Bitkit.KeychainError.failedToSave
                        }
                    },
                    deleteKeychainValue: { key in
                        if key.storageKey == KeychainEntryType.paykitSession.storageKey ? failure == "session" : failure == "secret" {
                            throw Bitkit.KeychainError.failedToDelete
                        }
                    },
                    removeOwnSharedRecords: {
                        if failure == "shared" {
                            throw Bitkit.KeychainError.failedToDelete
                        }
                    },
                    forgetSessionAccess: {},
                    signInWithSecretKey: { _ in
                        XCTFail("No sign-in beside another profile's credentials")
                        return "unused-session"
                    },
                    activateRestoredIdentity: { _ in XCTFail("The restored identity isn't in place") }
                )
                XCTFail("Expected the restore to fail: \(failure)")
            } catch {
                XCTAssertTrue(error is Bitkit.KeychainError, "\(error)")
                XCTAssertTrue(BackupRestoreFailurePolicy.isFatal(.metadata, error: error), "The restore runs again")
            }
        }
    }

    func testRestoreSessionBackupStateForLegacyExternalSessionClearsCredentials() async throws {
        let json = #"{"kind":"externalSession","sessionSecret":"external-session"}"#
        let backup = try JSONDecoder().decode(PubkySessionBackupV1.self, from: XCTUnwrap(json.data(using: .utf8)))
        XCTAssertNil(backup.kind)

        var store = makeKeychainStore(
            paykitSession: "stale-session",
            pubkySecretKey: "local-secret"
        )
        var didRemoveSharedRecords = false

        try await PubkyProfileManager.restoreSessionBackupState(
            backup,
            loadKeychainString: { store[$0.storageKey] },
            persistKeychainString: { store[$0.storageKey] = $1 },
            deleteKeychainValue: { store.removeValue(forKey: $0.storageKey) },
            removeOwnSharedRecords: { didRemoveSharedRecords = true },
            forgetSessionAccess: {},
            signInWithSecretKey: { _ in
                XCTFail("A legacy external session should not sign in")
                return "unused-session"
            }
        )

        XCTAssertNil(store[KeychainEntryType.paykitSession.storageKey])
        XCTAssertNil(store[KeychainEntryType.pubkySecretKey.storageKey])
        XCTAssertTrue(didRemoveSharedRecords)
    }

    func testRestoreSessionBackupStateForLocalSeedDerivesSecretAndClearsSession() async throws {
        var store = makeKeychainStore(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
            paykitSession: "stale-session"
        )
        var activated: [String] = []

        try await PubkyProfileManager.restoreSessionBackupState(
            PubkySessionBackupV1(kind: .localSeed),
            loadKeychainString: { key in
                if case .bip39Passphrase = key {
                    XCTFail("Pubky key derivation should not read the wallet passphrase")
                }
                return store[key.storageKey]
            },
            persistKeychainString: { key, value in
                store[key.storageKey] = value
            },
            deleteKeychainValue: { key in
                store.removeValue(forKey: key.storageKey)
            },
            forgetSessionAccess: {},
            signInWithSecretKey: { secretKey in
                XCTAssertFalse(secretKey.isEmpty)
                store[KeychainEntryType.pubkySecretKey.storageKey] = secretKey
                store[KeychainEntryType.paykitSession.storageKey] = "fresh-session"
                return "fresh-session"
            },
            activateRestoredIdentity: { activated.append($0) }
        )

        XCTAssertEqual(activated.count, 1, "The restored identity is activated through the seam, never the app's own defaults")
        XCTAssertEqual(store[KeychainEntryType.paykitSession.storageKey], "fresh-session")
        XCTAssertFalse(store[KeychainEntryType.pubkySecretKey.storageKey, default: ""].isEmpty)
    }

    func testRestoreSessionBackupStateForLocalSeedKeepsSecretWhenSignInFails() async throws {
        var store = makeKeychainStore(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
            paykitSession: "stale-session"
        )
        var activated: [String] = []

        do {
            try await PubkyProfileManager.restoreSessionBackupState(
                PubkySessionBackupV1(kind: .localSeed),
                loadKeychainString: { key in
                    if case .bip39Passphrase = key {
                        XCTFail("Pubky key derivation should not read the wallet passphrase")
                    }
                    return store[key.storageKey]
                },
                persistKeychainString: { key, value in
                    store[key.storageKey] = value
                },
                deleteKeychainValue: { key in
                    store.removeValue(forKey: key.storageKey)
                },
                forgetSessionAccess: {},
                signInWithSecretKey: { _ in
                    throw PubkyServiceError.authFailed("offline")
                },
                activateRestoredIdentity: { activated.append($0) }
            )
            XCTFail("Expected sign-in failure")
        } catch {
            XCTAssertNil(store[KeychainEntryType.paykitSession.storageKey])
            let secretKey = store[KeychainEntryType.pubkySecretKey.storageKey, default: ""]
            XCTAssertFalse(secretKey.isEmpty)
            // A later sign-in then finds its own identity cached and keeps the overrides restored after this.
            let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secretKey)
            XCTAssertEqual(activated, [publicKey])
        }
    }

    // MARK: - Metadata backup payload

    func testMetadataBackupV1RoundTripsPubkySession() throws {
        let payload = MetadataBackupV1(
            version: 1,
            createdAt: 123,
            tagMetadata: [],
            cache: makeAppCacheData(),
            pubkySession: PubkySessionBackupV1(kind: .localSeed),
            pubkyContactProfileOverrides: nil
        )

        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(MetadataBackupV1.self, from: encoded)

        XCTAssertEqual(decoded.version, payload.version)
        XCTAssertEqual(decoded.createdAt, payload.createdAt)
        XCTAssertEqual(decoded.pubkySession, payload.pubkySession)
        XCTAssertEqual(decoded.cache.hasSeenProfileIntro, payload.cache.hasSeenProfileIntro)
    }

    func testMetadataBackupV1DecodesWithoutPubkySessionField() throws {
        let payload = MetadataBackupV1(
            version: 1,
            createdAt: 123,
            tagMetadata: [],
            cache: makeAppCacheData(),
            pubkySession: nil,
            pubkyContactProfileOverrides: nil
        )

        let encoded = try JSONEncoder().encode(payload)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let jsonWithoutPubkySession = json.filter { $0.key != "pubkySession" }
        let dataWithoutPubkySession = try JSONSerialization.data(withJSONObject: jsonWithoutPubkySession)
        let decoded = try JSONDecoder().decode(MetadataBackupV1.self, from: dataWithoutPubkySession)

        XCTAssertNil(decoded.pubkySession)
        XCTAssertEqual(decoded.cache.dismissedSuggestions, [])
    }

    func testMetadataBackupV1RoundTripsHwWalletNames() throws {
        let payload = MetadataBackupV1(
            version: 1,
            createdAt: 123,
            tagMetadata: [],
            cache: makeAppCacheData(),
            pubkySession: nil,
            pubkyContactProfileOverrides: nil,
            hwWalletNames: ["trezor:standard": "Cold Storage"]
        )

        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(MetadataBackupV1.self, from: encoded)

        XCTAssertEqual(decoded.hwWalletNames, ["trezor:standard": "Cold Storage"])
    }

    func testMetadataBackupV1CarriesDroppedJadeWalletsUnderTheSharedKey() throws {
        let payload = MetadataBackupV1(
            version: 1,
            createdAt: 123,
            tagMetadata: [],
            cache: makeAppCacheData(),
            pubkySession: nil,
            pubkyContactProfileOverrides: nil,
            droppedJadeWalletIds: ["jade:ns"]
        )

        let encoded = try JSONEncoder().encode(payload)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let decoded = try JSONDecoder().decode(MetadataBackupV1.self, from: encoded)

        XCTAssertEqual(json["droppedJadeWalletIds"] as? [String], ["jade:ns"])
        XCTAssertEqual(decoded.droppedJadeWalletIds, ["jade:ns"])
    }

    func testMetadataBackupV1CarriesDeletedContactsUnderTheSharedKey() throws {
        let payload = MetadataBackupV1(
            version: 1,
            createdAt: 123,
            tagMetadata: [],
            cache: makeAppCacheData(),
            pubkySession: nil,
            pubkyContactProfileOverrides: nil,
            pubkyDeletedContacts: ["pubkyme": ["pubkybob"]]
        )

        let encoded = try JSONEncoder().encode(payload)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let decoded = try JSONDecoder().decode(MetadataBackupV1.self, from: encoded)

        XCTAssertEqual(json["pubkyDeletedContacts"] as? [String: [String]], ["pubkyme": ["pubkybob"]])
        XCTAssertEqual(decoded.pubkyDeletedContacts, ["pubkyme": ["pubkybob"]])
    }

    /// The envelope is shared with bitkit-android, which wrote it without this field before it
    /// existed — and still omits it when no wallet is named.
    func testMetadataBackupV1DecodesWithoutHwWalletNamesField() throws {
        let payload = MetadataBackupV1(
            version: 1,
            createdAt: 123,
            tagMetadata: [],
            cache: makeAppCacheData(),
            pubkySession: nil,
            pubkyContactProfileOverrides: nil
        )

        let encoded = try JSONEncoder().encode(payload)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(json["hwWalletNames"], "a nil map must not be written as an explicit null")

        let decoded = try JSONDecoder().decode(MetadataBackupV1.self, from: encoded)
        XCTAssertNil(decoded.hwWalletNames)
        XCTAssertNil(json["pubkyDeletedContacts"])
        XCTAssertNil(json["droppedJadeWalletIds"])
        XCTAssertNil(decoded.droppedJadeWalletIds)
    }

    // MARK: - Profile Link Input Model

    func testProfileLinkInputHasUniqueIds() {
        let link1 = ProfileLinkInput(label: "Website", url: "https://example.com")
        let link2 = ProfileLinkInput(label: "Website", url: "https://example.com")

        XCTAssertNotEqual(link1.id, link2.id)
    }

    private func makeProfile(publicKey: String, name: String) -> PubkyProfile {
        PubkyProfile(
            publicKey: publicKey,
            name: name,
            bio: "bio",
            imageUrl: nil,
            links: [],
            tags: [],
            status: nil
        )
    }

    /// Runs `body` with a stored Pubky session secret, restoring whatever was stored before.
    @MainActor
    private func withStoredSessionSecret(_ body: () async throws -> Void) async throws {
        let savedSession = try Keychain.load(key: .paykitSession)
        defer {
            if let savedSession {
                try? Keychain.upsert(key: .paykitSession, data: savedSession)
            } else {
                try? Keychain.delete(key: .paykitSession)
            }
        }
        try Keychain.upsert(key: .paykitSession, data: Data("saved-session".utf8))
        try await body()
    }

    private func makeAvatarImage() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    /// A manager that adopted `ringKeyA` by reusing its found Ring row, tagged "friend" and "work", whose profile was then
    /// removed remotely. `stub` holds every remote read from then on, and this returns once the refresh of the reused
    /// profile, request 1, is waiting.
    @MainActor
    private func makeManagerAdoptingARemovedRingProfile(
        stub: RemoteProfileStub,
        publications: ProfilePublications,
        uploads: AvatarUploads
    ) async throws -> PubkyProfileManager {
        let tagged = PubkyProfile(publicKey: ringKeyA, name: "Alice", bio: "bio", imageUrl: nil, links: [], tags: ["friend", "work"], status: nil)
        await stub.setProfile(tagged, for: ringKeyA)
        let manager = PubkyProfileManager(
            remoteProfileResolver: { try await stub.resolve($0) },
            profilePublisher: { try await publications.publish($0, expectedIdentity: $1) },
            avatarUploader: { try await uploads.upload($0, expectedIdentity: $1) }
        )
        await manager.loadRingIdentityProfiles([bareRingKeyA])
        await stub.setProfile(nil, for: ringKeyA)
        await stub.setHoldsRequests(true)

        let adopted = try await manager.completeRingAdoptionForTesting(publicKey: ringKeyA)
        XCTAssertEqual(adopted?.tags, ["friend", "work"], "Adoption reuses the found row")
        await stub.waitForRequests(2)
        return manager
    }

    /// Profile commits and clears write these keys to the standard defaults.
    @MainActor
    private func withRestoredProfileDefaults(_ body: () async throws -> Void) async rethrows {
        let defaults = UserDefaults.standard
        let keys = [
            "pubky_profile_name", "pubky_profile_image_uri", "pubky_profile_identity", "pubky_profile_owner",
            "pubky_profile_setup_pending", "pubky_profile_deletion",
        ]
        let previousValues = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, previousValues) {
                defaults.set(value, forKey: key)
            }
        }
        defaults.removeObject(forKey: "pubky_profile_deletion")

        try await body()
    }

    /// Runs one case of a table-driven test, so an error it throws fails that case by name and the next case still runs.
    @MainActor
    private func withRestoredProfileDefaults(
        case name: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await withRestoredProfileDefaults(body)
        } catch {
            XCTFail("\(name): \(error)", file: file, line: line)
        }
    }

    /// Fails the test instead of hanging it when `condition` does not hold before the deadline.
    @MainActor
    private func waitUntil(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting until \(description)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeKeychainStore(
        mnemonic: String? = nil,
        paykitSession: String? = nil,
        pubkySecretKey: String? = nil
    ) -> [String: String] {
        var store: [String: String] = [:]

        if let mnemonic {
            store[KeychainEntryType.bip39Mnemonic(index: 0).storageKey] = mnemonic
        }

        if let paykitSession {
            store[KeychainEntryType.paykitSession.storageKey] = paykitSession
        }

        if let pubkySecretKey {
            store[KeychainEntryType.pubkySecretKey.storageKey] = pubkySecretKey
        }

        return store
    }

    private func makeAppCacheData() -> AppCacheData {
        AppCacheData(
            hasSeenContactsIntro: false,
            hasSeenProfileIntro: true,
            hasSeenNotificationsIntro: false,
            hasSeenQuickpayIntro: false,
            hasSeenShopIntro: false,
            hasSeenTransferToSavingsIntro: false,
            hasSeenWidgetsIntro: false,
            hasDismissedWidgetsOnboardingHint: false,
            appUpdateIgnoreTimestamp: 0,
            backupIgnoreTimestamp: 0,
            highBalanceIgnoreCount: 0,
            highBalanceIgnoreTimestamp: 0,
            dismissedSuggestions: [],
            lastUsedTags: []
        )
    }
}

private let bareRingKeyA = String(repeating: "y", count: 52)
private let bareRingKeyB = String(repeating: "b", count: 52)
private let bareRingKeyC = String(repeating: "n", count: 52)
private let ringKeyA = "pubky\(bareRingKeyA)"
private let ringKeyB = "pubky\(bareRingKeyB)"
private let ringKeyC = "pubky\(bareRingKeyC)"

/// Stands in for the remote profile lookup. While holding, each request waits for its own `release(request:)` and then
/// answers from the profiles set at that moment; a key with no profile fails as not found and an unreachable key fails as
/// offline. A request held, or a wait for requests, that outlasts the deadline fails the test and moves on instead of
/// hanging the suite.
private actor RemoteProfileStub {
    private static let deadline: Duration = .seconds(5)

    private(set) var requests: [String] = []
    /// Indexes of the requests whose task was cancelled by the time they answered.
    private(set) var cancelledRequests: Set<Int> = []
    private var profiles: [String: PubkyProfile]
    private var unreachableKeys: Set<String> = []
    private var isHolding: Bool
    private var heldRequests: [Int: CheckedContinuation<Void, Never>] = [:]
    private var requestWaiters: [UUID: (count: Int, continuation: CheckedContinuation<Void, Never>)] = [:]
    private let caseName: String?

    init(profiles: [String: PubkyProfile] = [:], holdsRequests: Bool = false, caseName: String? = nil) {
        self.profiles = profiles
        isHolding = holdsRequests
        self.caseName = caseName
    }

    func resolve(_ key: String) async throws -> PubkyProfile {
        let index = requests.count
        requests.append(key)
        for (id, waiter) in requestWaiters where waiter.count <= requests.count {
            requestWaiters[id] = nil
            waiter.continuation.resume()
        }

        if isHolding {
            await withCheckedContinuation { continuation in
                heldRequests[index] = continuation
                failAfterDeadline { await $0.expireHeldRequest(index) }
            }
        }
        if Task.isCancelled {
            cancelledRequests.insert(index)
        }
        guard !unreachableKeys.contains(key) else { throw URLError(.notConnectedToInternet) }
        guard let profile = profiles[key] else { throw PubkyServiceError.profileNotFound }
        return profile
    }

    func makeUnreachable(_ key: String) {
        unreachableKeys.insert(key)
    }

    func makeReachable(_ key: String) {
        unreachableKeys.remove(key)
    }

    func waitForRequests(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        guard requests.count < count else { return }
        let id = UUID()
        await withCheckedContinuation { continuation in
            requestWaiters[id] = (count, continuation)
            failAfterDeadline { await $0.expireRequestWaiter(id, file: file, line: line) }
        }
    }

    func setProfile(_ profile: PubkyProfile?, for key: String) {
        profiles[key] = profile
    }

    func setHoldsRequests(_ holds: Bool) {
        isHolding = holds
    }

    func release(request index: Int) {
        heldRequests.removeValue(forKey: index)?.resume()
    }

    private func failAfterDeadline(_ expire: @escaping @Sendable (RemoteProfileStub) async -> Void) {
        Task {
            try? await Task.sleep(for: Self.deadline)
            await expire(self)
        }
    }

    private func expireHeldRequest(_ index: Int) {
        guard let continuation = heldRequests.removeValue(forKey: index) else { return }
        XCTFail(named("Request \(index) was never released"))
        continuation.resume()
    }

    private func expireRequestWaiter(_ id: UUID, file: StaticString, line: UInt) {
        guard let waiter = requestWaiters.removeValue(forKey: id) else { return }
        XCTFail(named("Timed out waiting for \(waiter.count) requests; saw \(requests.count)"), file: file, line: line)
        waiter.continuation.resume()
    }

    private func named(_ message: String) -> String {
        caseName.map { "\($0): \(message)" } ?? message
    }
}

private let uploadedAvatarUri = "pubky://uploaded/avatar.jpg"

private struct AvatarUploadError: Error {}

private struct ProfilePublicationError: Error {}

private struct NoLiveSessionUploadError: LocalizedError {
    var errorDescription: String? {
        "cannot publish Paykit blob without an active Pubky session"
    }
}

/// Stands in for the SDK's avatar upload: records the identity each upload is for, and can hold uploads until released,
/// then let them succeed or fail. A wait for held uploads that outlasts the deadline fails the test instead of hanging.
private actor AvatarUploads {
    private(set) var expectedIdentities: [String?] = []
    private var isHolding = false
    private var failsReleasedUploads = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func hold() {
        isHolding = true
    }

    func release(failing: Bool = false) {
        isHolding = false
        failsReleasedUploads = failing
        held.forEach { $0.resume() }
        held.removeAll()
    }

    func upload(_: Data, expectedIdentity: String?) async throws -> String {
        expectedIdentities.append(expectedIdentity)
        if isHolding {
            await withCheckedContinuation { held.append($0) }
            if failsReleasedUploads {
                throw AvatarUploadError()
            }
        }
        return uploadedAvatarUri
    }

    func waitUntilHeld(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while held.count < count {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(count) held uploads; saw \(held.count)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Stands in for publishing the signed-in profile: records the identity each publication is for and each one published,
/// and can hold them until released, then let them succeed or fail. Once told which identity is signed in, it refuses,
/// like the SDK, a publication for another identity, checked together with the write. A wait for held publications that
/// outlasts the deadline fails the test instead of hanging the suite.
private actor ProfilePublications {
    private(set) var published: [PubkyProfileData] = []
    private(set) var expectedIdentities: [String?] = []
    private var signedInIdentity: String?
    private var isHolding = false
    private var failsReleasedPublications = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func signIn(_ identity: String) {
        signedInIdentity = identity
    }

    func hold() {
        isHolding = true
    }

    func release(failing: Bool = false) {
        isHolding = false
        failsReleasedPublications = failing
        held.forEach { $0.resume() }
        held.removeAll()
    }

    func publish(_ profile: PubkyProfileData, expectedIdentity: String?) async throws {
        expectedIdentities.append(expectedIdentity)
        if isHolding {
            await withCheckedContinuation { held.append($0) }
            if failsReleasedPublications {
                throw ProfilePublicationError()
            }
        }
        if let signedInIdentity, let expectedIdentity, expectedIdentity != signedInIdentity {
            throw PubkyServiceError.identityChanged
        }
        published.append(profile)
    }

    func waitUntilHeld(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while held.count < count {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(count) held publications; saw \(held.count)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
private class KeyDerivationProbeProfileManager: PubkyProfileManager {
    var didDeriveKeys = false
    var deriveKeysOperation: (() async throws -> (String, String))?

    override func deriveKeys() async throws -> (String, String) {
        didDeriveKeys = true
        if let deriveKeysOperation {
            return try await deriveKeysOperation()
        }
        throw PubkyServiceError.authFailed("key derivation probe")
    }
}

@MainActor
private final class RecoveryProfileManager: PubkyProfileManager {
    override func loadProfile() async {}
}

private func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> some Any,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {}
}

private actor SessionRecoveryAttempts {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

@MainActor
private final class ObservedProfileReadManager: PubkyProfileManager {
    private(set) var completedReads = 0

    override func loadProfile() async {
        await super.loadProfile()
        completedReads += 1
    }
}

private final class LockedCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []

    var values: [String] {
        lock.withLock { calls }
    }

    func append(_ call: String) {
        lock.withLock { calls.append(call) }
    }
}

/// The teardown seams the live app uses, kept while a test runs with them stubbed. Shared with the other suites whose
/// tests run a teardown.
@MainActor
enum TeardownSeams {
    typealias Seam = @MainActor () async -> Void
    private static var saved: (begin: Seam, stop: @MainActor (Bool) async -> Void, end: Seam, start: @MainActor () -> Void)?
    private static var savedV01: (
        remove: @MainActor (String) -> Void, ask: @MainActor (String) -> Void, drop: @MainActor () -> Void
    )?

    static func stub() {
        saved = (
            PubkyProfileManager.beginProfileTeardown, PubkyProfileManager.stopPaykitWallet, PubkyProfileManager.endProfileTeardown,
            PubkyProfileManager.startPaykitWallet
        )
        PubkyProfileManager.beginProfileTeardown = {}
        PubkyProfileManager.stopPaykitWallet = { _ in }
        PubkyProfileManager.endProfileTeardown = {}
        // A failed sign-out starts the wallet again, which must not reach the live Paykit wallet.
        PubkyProfileManager.startPaykitWallet = {}
        // None may touch the simulator's own defaults or homeserver.
        savedV01 = (
            PubkyProfileManager.removeV01EndpointsOnce, PubkyProfileManager.askForV01Removal, PubkyProfileManager.dropUnnamedV01Removal
        )
        PubkyProfileManager.removeV01EndpointsOnce = { _ in }
        PubkyProfileManager.askForV01Removal = { _ in }
        PubkyProfileManager.dropUnnamedV01Removal = {}
        // A sign-out that runs to the end leaves the live session, the simulator's keychain and its image cache alone.
        savedSessionEnd = (
            PubkyProfileManager.endSignedInSession, PubkyProfileManager.forgetUnrestoredSession,
            PubkyProfileManager.clearAppStateAfterSignOut
        )
        PubkyProfileManager.endSignedInSession = { _ in }
        PubkyProfileManager.forgetUnrestoredSession = { _ in }
        PubkyProfileManager.clearAppStateAfterSignOut = {}
    }

    private static var savedSessionEnd: (
        end: @Sendable (ContinuousClock.Instant) async throws -> Void,
        forget: @Sendable (ContinuousClock.Instant) async throws -> Void,
        clear: @Sendable () async -> Void
    )?

    static func restore() {
        guard let saved else { return }
        PubkyProfileManager.beginProfileTeardown = saved.begin
        PubkyProfileManager.stopPaykitWallet = saved.stop
        PubkyProfileManager.endProfileTeardown = saved.end
        PubkyProfileManager.startPaykitWallet = saved.start
        self.saved = nil
        if let savedV01 {
            PubkyProfileManager.removeV01EndpointsOnce = savedV01.remove
            PubkyProfileManager.askForV01Removal = savedV01.ask
            PubkyProfileManager.dropUnnamedV01Removal = savedV01.drop
            self.savedV01 = nil
        }
        if let savedSessionEnd {
            PubkyProfileManager.endSignedInSession = savedSessionEnd.end
            PubkyProfileManager.forgetUnrestoredSession = savedSessionEnd.forget
            PubkyProfileManager.clearAppStateAfterSignOut = savedSessionEnd.clear
            self.savedSessionEnd = nil
        }
    }
}

final class TeardownEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func record(_ event: String) {
        lock.withLock { events.append(event) }
    }

    /// The events so far, which it then forgets.
    func take() -> [String] {
        lock.withLock {
            defer { events = [] }
            return events
        }
    }
}

/// What a profile deletion did, in order.
@MainActor
private final class DeletionSteps {
    var all: [String] = []
}
