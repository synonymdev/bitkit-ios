@testable import Bitkit
import XCTest

final class PubkyIdentityRepublishTests: XCTestCase {
    private let publicKey = "3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
    private let now = Date(timeIntervalSince1970: 1000)

    func testClockRollbackRetriesPublicationAndResumesThrottling() async {
        for published in [true, false] {
            let recorder = RepublishRecorder()
            recorder.operation = { _ in published }
            let republisher = recorder.makeRepublisher()

            await republisher.republishIfNeeded(publicKey: publicKey, now: now.addingTimeInterval(30 * 86400))
            await republisher.republishIfNeeded(publicKey: publicKey, now: now)
            await republisher.republishIfNeeded(publicKey: publicKey, now: now.addingTimeInterval(1))

            XCTAssertEqual(recorder.publicKeys.count, 2)
        }
    }

    func testSuccessfulPublicationIsThrottled() async {
        let recorder = RepublishRecorder()
        let republisher = recorder.makeRepublisher()

        await republisher.republishIfNeeded(publicKey: publicKey, now: now)
        await republisher.republishIfNeeded(publicKey: "pubky\(publicKey)", now: now.addingTimeInterval(1799))
        await republisher.republishIfNeeded(publicKey: publicKey, now: now.addingTimeInterval(1800))

        XCTAssertEqual(recorder.publicKeys, Array(repeating: "pubky\(publicKey)", count: 2))
    }

    func testMissingRecordAndFailuresRetryWithoutWaitingForSuccessInterval() async {
        for result in [Result<Bool, Error>.success(false), .failure(PubkyServiceError.profileNotFound)] {
            let recorder = RepublishRecorder()
            recorder.operation = { _ in try result.get() }
            let republisher = recorder.makeRepublisher()

            await republisher.republishIfNeeded(publicKey: publicKey, now: now)
            await republisher.republishIfNeeded(publicKey: publicKey, now: now.addingTimeInterval(59))
            await republisher.republishIfNeeded(publicKey: publicKey, now: now.addingTimeInterval(60))

            XCTAssertEqual(recorder.publicKeys.count, 2)
        }
    }

    func testNewIdentityDoesNotInheritPreviousIdentityThrottle() async {
        let recorder = RepublishRecorder()
        let republisher = recorder.makeRepublisher()
        let otherKey = String(publicKey.dropLast()) + "y"

        await republisher.republishIfNeeded(publicKey: publicKey, now: now)
        await republisher.republishIfNeeded(publicKey: otherKey, now: now)

        XCTAssertEqual(recorder.publicKeys, ["pubky\(publicKey)", "pubky\(otherKey)"])
    }

    func testWithoutAPublicKeyTheCurrentIdentityIsPublished() async {
        let recorder = RepublishRecorder()
        let republisher = recorder.makeRepublisher(currentIdentity: publicKey)

        await republisher.republishIfNeeded(now: now)

        XCTAssertEqual(recorder.publicKeys, ["pubky\(publicKey)"])
    }

    func testConcurrentTriggersDoNotOverlapPublication() async {
        let started = expectation(description: "Publication started")
        let gate = AsyncStream<Void>.makeStream()
        let recorder = RepublishRecorder()
        recorder.operation = { _ in
            started.fulfill()
            for await _ in gate.stream {
                break
            }
            return true
        }
        let republisher = recorder.makeRepublisher()
        let first = Task { await republisher.republishIfNeeded(publicKey: publicKey, now: now) }
        await fulfillment(of: [started], timeout: 1)

        await republisher.republishIfNeeded(publicKey: publicKey, now: now.addingTimeInterval(3600))
        XCTAssertEqual(recorder.publicKeys.count, 1)

        gate.continuation.finish()
        _ = await first.value
    }

    func testSlowPublicationDoesNotHoldCallerOrOverlapRetry() async {
        let started = expectation(description: "Publication started")
        let returned = expectation(description: "Caller returned")
        let finished = expectation(description: "Publication finished")
        let gate = AsyncStream<Void>.makeStream()
        let work = Task {
            for await _ in gate.stream {}
            return true
        }
        let recorder = RepublishRecorder()
        recorder.operation = { _ in
            started.fulfill()
            let result = await work.value
            finished.fulfill()
            return result
        }
        let republisher = recorder.makeRepublisher()
        let caller = Task {
            await republisher.republishIfNeeded(publicKey: publicKey, now: now, timeout: .milliseconds(20))
            returned.fulfill()
        }
        await fulfillment(of: [started, returned], timeout: 1)

        await republisher.republishIfNeeded(publicKey: publicKey, now: now.addingTimeInterval(3600))
        XCTAssertEqual(recorder.publicKeys.count, 1)

        gate.continuation.finish()
        await fulfillment(of: [finished], timeout: 1)
        await caller.value

        recorder.operation = { _ in true }
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        repeat {
            await republisher.republishIfNeeded(publicKey: publicKey, now: now.addingTimeInterval(3600))
            if recorder.publicKeys.count == 2 {
                break
            }
            await Task.yield()
        } while ContinuousClock.now < deadline
        XCTAssertEqual(recorder.publicKeys.count, 2)
    }

    func testStartedRepublishReturnsWhilePublicationIsStillRunning() async {
        let started = expectation(description: "Publication started")
        let finishedBeforeGateOpened = expectation(description: "Publication finished before the gate opened")
        finishedBeforeGateOpened.isInverted = true
        let finished = expectation(description: "Publication finished")
        let gate = AsyncStream<Void>.makeStream()
        let recorder = RepublishRecorder()
        recorder.operation = { _ in
            started.fulfill()
            var gateOpened = false
            for await _ in gate.stream {
                gateOpened = true
                break
            }
            if !gateOpened {
                finishedBeforeGateOpened.fulfill()
            }
            finished.fulfill()
            return true
        }
        let republisher = recorder.makeRepublisher()

        republisher.startRepublish(publicKey: publicKey)
        await fulfillment(of: [started], timeout: 1)
        // A caller that awaited the republish would return only once its timeout cancelled the publication, ending the
        // gate loop without the gate opening.
        await fulfillment(of: [finishedBeforeGateOpened], timeout: 0.2)
        XCTAssertEqual(recorder.publicKeys, ["pubky\(publicKey)"])

        gate.continuation.yield()
        await fulfillment(of: [finished], timeout: 1)
    }

    func testApprovalWaitsForTheSigningIdentityPublicationSignInStarted() async throws {
        let signingKey = try XCTUnwrap(PubkyPublicKeyFormat.normalized(PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)))
        let started = expectation(description: "Publication started")
        let published = expectation(description: "Publication finished")
        let proceeded = expectation(description: "Approval proceeded")
        let gate = AsyncStream<Void>.makeStream()
        let recorder = RepublishRecorder()
        recorder.operation = { _ in
            started.fulfill()
            for await _ in gate.stream {
                break
            }
            published.fulfill()
            return true
        }
        let republisher = recorder.makeRepublisher()
        // Sign-in starts the republish this way and does not wait for it.
        republisher.startRepublish(publicKey: signingKey)
        await fulfillment(of: [started], timeout: 1)

        let caller = Task {
            // The Ring approval then fails on its invalid URL, which still shows the approval went ahead.
            try? await PubkyService.approveRingAuth(authUrl: "invalid-auth-url", secretKeyHex: secretKeyHex, republisher: republisher)
            proceeded.fulfill()
        }
        try await Task.sleep(for: .milliseconds(200))
        gate.continuation.yield()

        await fulfillment(of: [published, proceeded], timeout: 2, enforceOrder: true)
        await caller.value
        XCTAssertEqual(recorder.publicKeys, [signingKey], "The approval waits for the running publication instead of starting another")
    }

    func testAnApprovalPublishesItsOwnIdentityAfterAnotherIdentitysPublication() async throws {
        let signingKey = try XCTUnwrap(PubkyPublicKeyFormat.normalized(PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)))
        let started = expectation(description: "Publication started")
        let gate = AsyncStream<Void>.makeStream()
        let recorder = RepublishRecorder()
        recorder.operation = { key in
            guard key != signingKey else { return true }
            started.fulfill()
            for await _ in gate.stream {
                break
            }
            return true
        }
        let republisher = recorder.makeRepublisher()
        republisher.startRepublish(publicKey: publicKey)
        await fulfillment(of: [started], timeout: 1)

        let approval = Task { await republisher.republishBeforeApproval(publicKey: signingKey, timeout: .seconds(2)) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.publicKeys, ["pubky\(publicKey)"], "The approval waits for the publication already running")
        gate.continuation.yield()
        await approval.value

        XCTAssertEqual(recorder.publicKeys, ["pubky\(publicKey)", signingKey])
    }

    func testTwoApprovalsAtOnceEachFollowTheirOwnPublication() async throws {
        let signingKey = try XCTUnwrap(PubkyPublicKeyFormat.normalized(PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)))
        let recorder = RepublishRecorder()
        recorder.operation = { _ in
            try await Task.sleep(for: .milliseconds(50))
            return true
        }
        let republisher = recorder.makeRepublisher()

        let otherKey = publicKey
        async let first: Void = republisher.republishBeforeApproval(publicKey: otherKey, timeout: .seconds(2))
        async let second: Void = republisher.republishBeforeApproval(publicKey: signingKey, timeout: .seconds(2))
        _ = await (first, second)

        XCTAssertEqual(Set(recorder.publicKeys), ["pubky\(publicKey)", signingKey], "Neither approval goes ahead unpublished")
    }

    func testApprovalStopsWaitingForARunningPublicationAtTheCap() async {
        let started = expectation(description: "Publication started")
        let gate = AsyncStream<Void>.makeStream()
        let recorder = RepublishRecorder()
        recorder.operation = { _ in
            started.fulfill()
            for await _ in gate.stream {}
            return true
        }
        let republisher = recorder.makeRepublisher()
        republisher.startRepublish(publicKey: publicKey)
        await fulfillment(of: [started], timeout: 1)

        let clock = ContinuousClock()
        let waitStarted = clock.now
        await republisher.republishBeforeApproval(publicKey: publicKey, timeout: .milliseconds(100))

        XCTAssertGreaterThanOrEqual(clock.now - waitStarted, .milliseconds(100))
        XCTAssertEqual(recorder.publicKeys, ["pubky\(publicKey)"])
        gate.continuation.finish()
    }

    func testAuthRepublishesSigningIdentityBeforeApprovalEvenWhenPublicationFails() async throws {
        let expectedKey = try XCTUnwrap(PubkyPublicKeyFormat.normalized(PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)))
        for result in [Result<Bool, Error>.success(true), .failure(PubkyServiceError.profileNotFound)] {
            let recorder = RepublishRecorder()
            recorder.operation = { _ in try result.get() }
            let republisher = recorder.makeRepublisher()

            do {
                try await PubkyService.approveRingAuth(authUrl: "invalid-auth-url", secretKeyHex: secretKeyHex, republisher: republisher)
                XCTFail("The invalid Ring URL must fail once the approval goes ahead")
            } catch {
                XCTAssertFalse(error is CancellationError, "\(error)")
            }

            XCTAssertEqual(recorder.publicKeys, [expectedKey])
        }
    }

    func testCancellationDuringPublicationStopsAllAuthApprovalPaths() async {
        for kind in Approval.allCases {
            let started = expectation(description: "Publication started for \(kind)")
            let gate = AsyncStream<Void>.makeStream()
            let recorder = RepublishRecorder()
            recorder.operation = { _ in
                started.fulfill()
                for await _ in gate.stream {}
                return true
            }
            let republisher = recorder.makeRepublisher()
            let caller = Task { try await approve(kind, using: republisher) }
            await fulfillment(of: [started], timeout: 1)

            caller.cancel()
            do {
                try await caller.value
                XCTFail("Cancelled \(kind) approval must throw")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(kind): \(error)")
            }
            gate.continuation.finish()
        }
    }

    private let secretKeyHex = String(repeating: "01", count: 32)

    private enum Approval: CaseIterable {
        case ordinary, companion, ring
    }

    private func approve(_ kind: Approval, using republisher: PubkyIdentityRepublisher) async throws {
        let authUrl = "pubkyauth://signin_grant?caps=/pub/example/:rw&relay=https://httprelay.pubky.app/inbox/" +
            "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s" +
            "&cid=paykit.test&cpk=5jsjx1o6fzu6aeeo697r3i5rx15zq41kikcye8wtwdqm4nb4tryo"
        switch kind {
        case .ordinary:
            try await PubkyService.approveAuth(
                authUrl: authUrl, expectedCapabilities: "/pub/example/:rw", approvedClientID: "paykit.test",
                secretKeyHex: secretKeyHex, republisher: republisher
            )
        case .companion:
            try await PubkyService.approveAuthWithCompanionClaim(
                authUrl: authUrl, approvedClientID: "paykit.test", claim: .watchOnlyAccountV1,
                accountPayload: Data([1]) + Data(repeating: 0, count: 83),
                secretKeyHex: secretKeyHex, republisher: republisher
            )
        case .ring:
            try await PubkyService.approveRingAuth(authUrl: "invalid-auth-url", secretKeyHex: secretKeyHex, republisher: republisher)
        }
    }
}

private final class RepublishRecorder: @unchecked Sendable {
    var publicKeys: [String] = []
    var operation: (String) async throws -> Bool = { _ in true }

    func makeRepublisher(currentIdentity: String? = nil) -> PubkyIdentityRepublisher {
        PubkyIdentityRepublisher(
            publish: { publicKey in
                self.publicKeys.append(publicKey)
                return try await self.operation(publicKey)
            },
            currentIdentity: { currentIdentity }
        )
    }
}
