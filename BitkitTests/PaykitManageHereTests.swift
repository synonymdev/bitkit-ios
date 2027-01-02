@testable import Bitkit
import os
import Paykit
import XCTest

final class PaykitManageHereTests: XCTestCase {
    private static let secretKeyHex = String(repeating: "11", count: 32)

    private final class Run {
        var steps: [String] = []
        var isWalletOpen = false
        /// Whether the wallet's enrollment takes over while it opens, as after Ring removed Bitkit.
        var takesOverWhileOpening = false
        /// How many openings leave the wallet closed.
        var closedOpenings = 0
        var openFailure: Error?
        var sessionFailure: Error?
        var takeOverFailure: Error?
        var mayStart = true
    }

    private func managing(_ run: Run) -> PaykitManageHere {
        let wallet = PaykitSigningWallet(
            host: FakeAppHost(), publicKey: FakeAppHost.publicKey,
            signerCare: .init(
                restore: { _ in }, keepId: { _ in }, startAccountAgain: { _, _, _ in }, noteSigner: { _ in },
                takeOverSigning: { identitySecret in
                    XCTAssertEqual(identitySecret, Self.secretKeyHex.hexaData)
                    run.steps.append("takeOver")
                    if let failure = run.takeOverFailure {
                        throw failure
                    }
                }
            ),
            sign: { _, _ in throw WalletError.Closed }, revokeStore: {}
        )
        var managing = PaykitManageHere()
        managing.secretKeyHex = { Self.secretKeyHex }
        managing.mayStart = { _ in run.mayStart }
        managing.endRingSignIn = { run.steps.append("endRingSignIn") }
        managing.takeSession = { _, _ in
            run.steps.append("session")
            if let failure = run.sessionFailure {
                throw failure
            }
        }
        managing.signer = { run.isWalletOpen ? PaykitAppSigner(secretKeyHex: $0, wallet: wallet) : nil }
        managing.openWallet = { takeOver in
            run.steps.append("open")
            guard run.closedOpenings == 0 else {
                run.closedOpenings -= 1
                return run.openFailure
            }
            if run.takesOverWhileOpening {
                try? await takeOver.once { run.steps.append("takeOverInEnrollment") }
            }
            run.isWalletOpen = true
            return nil
        }
        managing.didTakeOver = { run.steps.append("done") }
        return managing
    }

    func testTheTapEndsRingsSignInThenTakesItsOwnSessionAndSigningOverOnce() async throws {
        let run = Run()
        run.isWalletOpen = true

        try await managing(run).run()

        XCTAssertEqual(run.steps, ["endRingSignIn", "session", "takeOver", "done"])
    }

    func testAClosedWalletIsOpenedAndItsEnrollmentTakesOver() async throws {
        let run = Run()
        run.takesOverWhileOpening = true

        try await managing(run).run()

        XCTAssertEqual(run.steps, ["endRingSignIn", "session", "open", "takeOverInEnrollment", "done"])
    }

    func testAnOpenedWalletWhoseEnrollmentNeededNoApprovalTakesOverAfterIt() async throws {
        let run = Run()

        try await managing(run).run()

        XCTAssertEqual(run.steps, ["endRingSignIn", "session", "open", "takeOver", "done"])
    }

    func testAStartThatWasUnderWayAtTheTapIsFollowedByOneThatTakesOver() async throws {
        let run = Run()
        run.closedOpenings = 1
        run.openFailure = WalletError.NotSigner
        run.takesOverWhileOpening = true

        try await managing(run).run()

        XCTAssertEqual(run.steps, ["endRingSignIn", "session", "open", "open", "takeOverInEnrollment", "done"])
    }

    func testNothingIsDoneByAWalletThatStaysClosedOrASessionThatFails() async {
        let closed = Run()
        closed.closedOpenings = 2
        closed.openFailure = WalletError.UpdateRequired
        do {
            try await managing(closed).run()
            XCTFail("expected a failure")
        } catch WalletError.UpdateRequired {} catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertFalse(closed.steps.contains("takeOver") || closed.steps.contains("done"))

        let offline = Run()
        offline.isWalletOpen = true
        offline.sessionFailure = PubkyServiceError.identityChanged
        _ = try? await managing(offline).run()
        XCTAssertEqual(offline.steps, ["endRingSignIn", "session"])

        let unwanted = Run()
        unwanted.mayStart = false
        _ = try? await managing(unwanted).run()
        XCTAssertEqual(unwanted.steps, [])
    }

    func testNothingSaysItWorkedBeforePaykitAnswered() async {
        let run = Run()
        run.isWalletOpen = true
        run.takeOverFailure = WalletError.NotSigner

        do {
            try await managing(run).run()
            XCTFail("expected a failure")
        } catch WalletError.NotSigner {} catch {
            XCTFail("Unexpected error \(error)")
        }

        XCTAssertEqual(run.steps, ["endRingSignIn", "session", "takeOver"])
    }

    func testATakeoverThatWaitsForTheSignerEndsOnceItIsNoLongerWanted() async throws {
        let mayStart = OSAllocatedUnfairLock(initialState: true)
        let takeOver = PaykitSigningTakeOver(identity: "") { mayStart.withLock { $0 } }
        var calls = 0

        do {
            try await takeOver.once {
                calls += 1
                // As after a sign-out.
                mayStart.withLock { $0 = false }
                guard calls > 1 else { throw WalletError.Storage(failure: .InUse) }
            }
            XCTFail("expected a cancellation")
        } catch is CancellationError {}

        XCTAssertEqual(calls, 1)
        XCTAssertFalse(takeOver.isDone)
    }

    func testATapWhileOneRunsWaitsForThatOne() async throws {
        let run = Run()
        run.isWalletOpen = true
        var slow = managing(run)
        let answer = AsyncStream.makeStream(of: Void.self)
        slow.endRingSignIn = {
            run.steps.append("endRingSignIn")
            for await _ in answer.stream {}
        }

        let other = Run()
        let first = PaykitManageHere.start(slow)
        let second = PaykitManageHere.start(managing(other))
        XCTAssertEqual(second, first)
        XCTAssertNotNil(PaykitManageHere.current)
        answer.continuation.finish()
        try await first.value
        try await second.value

        XCTAssertEqual(run.steps.filter { $0 == "takeOver" }.count, 1)
        XCTAssertEqual(other.steps, [])
        XCTAssertNil(PaykitManageHere.current)
    }

    @MainActor
    func testTheUserIsToldOnceThatARunWithoutAnswerIsNotConfirmed() async throws {
        var told = 0
        try await PaykitManageHere.follow(Task {}, limit: .seconds(60)) { told += 1 }
        XCTAssertEqual(told, 0)

        let answer = AsyncStream.makeStream(of: Void.self)
        let slow = Task<Void, Error> { for await _ in answer.stream {} }
        try await PaykitManageHere.follow(slow, limit: .milliseconds(10)) {
            told += 1
            answer.continuation.finish()
        }
        XCTAssertEqual(told, 1)
        XCTAssertEqual(PaykitManageHere.answerLimit, .seconds(9))
    }

    func testItIsOfferedOnlyWithAKeyOfBitkitsOwnAndNotWhileAnotherPhoneUsesTheWallet() {
        XCTAssertTrue(PaykitManageHere.canManage(secretKeyHex: { Self.secretKeyHex }, isPaused: false))
        XCTAssertFalse(PaykitManageHere.canManage(secretKeyHex: { nil }, isPaused: false))
        XCTAssertFalse(PaykitManageHere.canManage(secretKeyHex: { Self.secretKeyHex }, isPaused: true))
        XCTAssertTrue(AuthorizedAppsView.Content.otherSigner.offersManageHere { true })
        XCTAssertFalse(AuthorizedAppsView.Content.otherSigner.offersManageHere { false })
        for content in [AuthorizedAppsView.Content.failed, .loading, .updateRequired, .apps([])] {
            XCTAssertFalse(content.offersManageHere { true })
        }
    }
}
