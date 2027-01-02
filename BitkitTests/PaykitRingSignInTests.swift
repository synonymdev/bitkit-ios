@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

final class PaykitRingSignInTests: XCTestCase {
    private static let pubky = "pubky" + String(repeating: "y", count: 52)
    private static let otherPubky = "pubky" + String(repeating: "b", count: 52)

    private enum Step: CaseIterable {
        case begin, prepare, saveRequest, openRing, takeGrant, saveGrant, accept, saveAcceptance, install, saveEnrollment, adoptStore,
             saveInstalled, acknowledge
    }

    private struct Killed: Error {}

    /// One launch of Bitkit. Once killed, nothing it still does reaches the phone or a server.
    private final class Launch: @unchecked Sendable {
        var isAlive = true
        var killAt: Step?
        var killsAfterStep = false
    }

    /// The phone's keychain and stores, the relay, the homeserver and Pubky Ring, on a clock that only waits move.
    private final class World: @unchecked Sendable {
        private let lock = NSRecursiveLock()
        private var clock = Date(timeIntervalSince1970: 1_800_000_000)
        private var events: [(at: Date, run: () async -> Void)] = []
        private var secrets = 0

        var saved: PaykitRingSignInState?
        /// Every request saved so far, by its secret: Ring can still answer one Bitkit dropped.
        var requests: [Data: PaykitRingSignInState] = [:]
        var enrollment: PaykitEnrollmentState?
        var hasPendingStore = false
        /// Whether the pubky asked about is one made in Bitkit, whose key the phone has.
        var isOwnPubky = false
        var isOwnKeyUnreadable = false
        var isRingsPubky = false
        var areRingsRecordsUnreadable = false
        var isTakingOver = false
        /// What the next reads of the saved sign-in fail with.
        var savedReadFailures: [Error] = []
        var marker: PaykitEnrollmentState?
        var openedLinks: [URL] = []
        var steps: [Step] = []
        var grants: [Data: PubkyGrantSession] = [:]
        var approvals: [String: DispatchApproval] = [:]
        var startedRequests: [String: Data] = [:]
        var cancelledRequests: Set<String> = []
        var revoked: [String] = []
        var acceptedIdentities: [String] = []
        var installs = 0
        var walletCloses = 0
        var whileInstalling: () async -> Void = {}
        var whileRevoking: () async -> Void = {}
        var acknowledged: [(receipt: DispatchApprovalReceipt, at: Date)] = []
        var acknowledgments: [DispatchAcknowledgment] = []
        var approvalFailures: [DispatchApprovalError] = []
        var installFailures: [Error] = []
        /// What the homeserver says next about the session Ring granted: it stands, it ended, or why nobody knows. It stands by default.
        var answers: [Result<Bool, Error>] = []
        var askedSessions: [String] = []
        /// The pubkys kept as ones Ring took back Bitkit's access to.
        var ended: [String] = []
        /// What the next try of a step fails with. An error of the app as `Bitkit.`: the tests have a copy of some of its types.
        var failures: [Step: Error] = [:]
        /// What the app asks the homeserver for, its own record first.
        var capabilities = "/pub/pubky-dispatch/v1/apps/a1.json:rw"
        /// What of it the user grants, nil for all.
        var granted: String?
        var isRingInstalled = true
        var mayTakeWallet = true
        var ring: (URL) async -> Void = { _ in }

        var now: Date {
            lock.withLock { clock }
        }

        /// Lets other tasks run until `isDone`, which is read under the lock they write under.
        func settle(_ isDone: () -> Bool) async {
            for _ in 0 ..< 10000 {
                guard !lock.withLock(isDone) else { return }
                await Task.yield()
            }
        }

        func after(_ seconds: TimeInterval, _ run: @escaping () async -> Void) {
            lock.withLock { events.append((clock.addingTimeInterval(seconds), run)) }
        }

        func wait(_ seconds: TimeInterval) async {
            let due = lock.withLock {
                clock.addTimeInterval(seconds)
                let due = events.filter { $0.at <= clock }
                events.removeAll { $0.at <= clock }
                return due
            }
            for event in due {
                await event.run()
            }
            await Task.yield()
        }

        // MARK: Pubky Ring

        func query(_ url: URL, _ name: String) -> String? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }

        /// What Ring opens to return, with what it adds to an error.
        func returnLink(_ request: URL, _ name: String, code: String? = nil) throws -> URL {
            var link = try XCTUnwrap(query(request, name))
            if let code {
                link += "&errorCode=\(code.replacingOccurrences(of: "/", with: "%2F"))&errorMessage=Something+went+wrong"
            }
            return try XCTUnwrap(URL(string: link))
        }

        /// Ring sends its approval first, then the grant.
        func approve(_ request: URL, as pubky: String = PaykitRingSignInTests.pubky, sendsApproval: Bool = true) {
            lock.withLock {
                guard let secret = query(request, "secret").map({ Data($0.utf8) }), let state = requests[secret] else {
                    return XCTFail("Ring got no saved request")
                }
                if sendsApproval {
                    approvals[state.link] = DispatchApproval(
                        claim: Data([7]), receipt: DispatchApprovalReceipt(progress: Data([0]), retryAtMs: nil)
                    )
                }
                grants[secret] = PubkyGrantSession(
                    sessionSecret: "session-\(String(decoding: secret, as: UTF8.self))", publicKey: String(pubky.dropFirst(5)),
                    clientId: PubkySessionService.clientID, capabilities: granted ?? state.capabilities
                )
            }
        }

        // MARK: Bitkit's calls

        private func step<T>(_ step: Step, _ launch: Launch, _ body: () throws -> T) throws -> T {
            try lock.withLock {
                guard launch.isAlive else { throw Killed() }
                if launch.killAt == step, !launch.killsAfterStep {
                    launch.isAlive = false
                    throw Killed()
                }
                if let failure = failures.removeValue(forKey: step) {
                    throw failure
                }
                steps.append(step)
                let value = try body()
                if launch.killAt == step {
                    launch.isAlive = false
                    throw Killed()
                }
                return value
            }
        }

        private static func saveStep(_ state: PaykitRingSignInState) -> Step {
            switch state.step {
            case .waiting: .saveRequest
            case .granted: .saveGrant
            case .accepted: .saveAcceptance
            case .acknowledging: .saveInstalled
            }
        }

        private func bringStore() {
            guard enrollment?.awaitsStore == true else { return }
            installs += hasPendingStore ? 1 : 0
            hasPendingStore = false
            enrollment?.awaitsStore = nil
        }

        func calls(_ launch: Launch = Launch()) -> PaykitRingSignInCalls {
            var randoms: UInt8 = 0
            var calls = PaykitRingSignInCalls(
                begin: { _ in
                    try self.step(.begin, launch) {
                        self.hasPendingStore = true
                        return (Data([0xA1]), self.capabilities)
                    }
                },
                prepare: { _, grant in
                    try self.step(.prepare, launch) {
                        self.hasPendingStore = true
                        XCTAssertEqual(grant.capabilities, self.capabilities)
                        return Data([2])
                    }
                },
                accept: { _, pubky, claim in
                    try self.step(.accept, launch) {
                        XCTAssertEqual(claim, Data([7]))
                        self.acceptedIdentities.append(pubky)
                    }
                },
                mayTakeWallet: { _ in self.lock.withLock { self.mayTakeWallet } },
                isStanding: { session, appId in
                    XCTAssertEqual(appId, Data([0xA1]))
                    return try self.lock.withLock {
                        guard launch.isAlive else { throw Killed() }
                        self.askedSessions.append(session)
                        return try self.answers.isEmpty ? true : self.answers.removeFirst().get()
                    }
                },
                keepEnd: { pubky in self.lock.withLock { self.ended.append(pubky) } },
                isInstalled: { state, session in
                    self.lock.withLock {
                        !self.hasPendingStore && self.enrollment?.appId == state.appId && self.enrollment?.ringSession == session
                    }
                },
                install: { _, _ in
                    try self.step(.install, launch) {
                        guard self.hasPendingStore else { throw PaykitRingWallet.StoreMissing() }
                        if !self.installFailures.isEmpty {
                            throw self.installFailures.removeFirst()
                        }
                    }
                    await self.whileInstalling()
                },
                closeWallet: { then in
                    self.lock.withLock { self.walletCloses += 1 }
                    try then()
                },
                adoptStore: { try self.step(.adoptStore, launch, self.bringStore) },
                discardStore: { self.lock.withLock {
                    if launch.isAlive {
                        self.bringStore()
                        self.hasPendingStore = false
                    }
                } },
                startGrant: { capabilities, key, secret in
                    try self.lock.withLock {
                        guard launch.isAlive else { throw Killed() }
                        self.secrets += secret == nil ? 1 : 0
                        let secret = secret ?? Data("s\(self.secrets)".utf8)
                        let id = "request-\(String(decoding: secret, as: UTF8.self))"
                        self.startedRequests[id] = secret
                        self.cancelledRequests.remove(id)
                        return PubkyGrantAuthRequest(
                            requestId: id,
                            authUrl: "pubkyauth://signin_grant?caps=\(capabilities)&secret=\(String(decoding: secret, as: UTF8.self))",
                            clientId: PubkySessionService.clientID, clientKey: Data([1]), clientSecretKey: key ?? "key", authSecret: secret,
                            capabilities: capabilities
                        )
                    }
                },
                awaitGrant: { id, seconds in
                    let grant = try self.lock.withLock { () throws -> PubkyGrantSession? in
                        guard launch.isAlive else { throw Killed() }
                        guard let secret = self.startedRequests[id], self.grants[secret] != nil else { return nil }
                        // The relay hands a grant out once.
                        return try self.step(.takeGrant, launch) { self.grants.removeValue(forKey: secret) }
                    }
                    if let grant {
                        return grant
                    }
                    await self.wait(TimeInterval(seconds))
                    throw PubkyError.Transport(reason: "not approved in time")
                },
                cancelGrant: { id in self.lock.withLock { _ = self.cancelledRequests.insert(id) } },
                revoke: { session in
                    self.lock.withLock {
                        if launch.isAlive {
                            self.revoked.append(session)
                        }
                    }
                    await self.whileRevoking()
                },
                link: { url, _ in "\(url)&request=signed" },
                awaitApproval: { link, seconds in
                    let approval = try self.lock.withLock { () throws -> DispatchApproval? in
                        guard launch.isAlive else { throw Killed() }
                        if !self.approvalFailures.isEmpty {
                            throw self.approvalFailures.removeFirst()
                        }
                        return self.approvals[link]
                    }
                    if approval == nil {
                        await self.wait(TimeInterval(seconds))
                    }
                    return approval
                },
                acknowledge: { link, receipt in
                    try self.step(.acknowledge, launch) {
                        self.acknowledged.append((receipt, self.clock))
                        guard self.acknowledgments.isEmpty else { return self.acknowledgments.removeFirst() }
                        self.approvals[link] = nil
                        return .complete
                    }
                },
                openRing: { url in
                    guard (try? self.step(.openRing, launch) { self.openedLinks.append(url) }) != nil, self.isRingInstalled else { return false }
                    await self.ring(url)
                    return true
                },
                loadState: {
                    try self.lock.withLock {
                        guard self.savedReadFailures.isEmpty else { throw self.savedReadFailures.removeFirst() }
                        return self.saved
                    }
                },
                saveState: { state in
                    try self.step(Self.saveStep(state), launch) {
                        self.saved = state
                        self.requests[state.authSecret] = state
                    }
                },
                deleteState: { self.lock.withLock {
                    if launch.isAlive {
                        self.saved = nil
                    }
                } },
                saveEnrollment: { state in try self.step(.saveEnrollment, launch) { self.enrollment = state } },
                random: { count in
                    randoms += 1
                    return Data(repeating: randoms, count: count)
                },
                now: { self.now },
                sleep: { duration in await self.wait(TimeInterval(duration.components.seconds)) }
            )
            calls.isOwnPubky = { _ in
                try self.lock.withLock {
                    guard !self.isOwnKeyUnreadable else { throw Bitkit.KeychainError.failedToLoad }
                    return self.isOwnPubky
                }
            }
            calls.isRingsPubky = { _ in
                try self.lock.withLock {
                    guard !self.areRingsRecordsUnreadable else { throw Bitkit.KeychainError.failedToLoad }
                    return self.isRingsPubky
                }
            }
            calls.isTakingOver = { self.lock.withLock { self.isTakingOver } }
            calls.loadMarker = { self.lock.withLock { self.marker ?? self.enrollment } }
            return calls
        }
    }

    private let world = World()

    private func waitForAcknowledgment() async {
        await world.settle { world.saved == nil }
    }

    // MARK: - Endings

    func testRingsApprovalEnrollsBitkitWithTheSessionRingGranted() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.ring = { [world] url in
            world.approve(url)
            _ = try? await signIn.receive(world.returnLink(url, "x-success"))
        }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
        XCTAssertEqual(world.acceptedIdentities, [Self.pubky])
        XCTAssertEqual(world.enrollment?.identity, Self.pubky)
        XCTAssertEqual(world.enrollment?.appId, Data([0xA1]))
        XCTAssertEqual(world.enrollment?.ringSession, "session-s1")
        XCTAssertEqual(world.enrollment?.awaitsFirstRead, true)
        XCTAssertEqual(world.revoked, [])
        await waitForAcknowledgment()
        XCTAssertNil(world.saved, "The link and its secrets go once the relay is cleared")
        XCTAssertEqual(world.acknowledged.count, 1)
    }

    /// Ring names its pubkys without the prefix, everything else of Bitkit with it.
    func testTheEnrollmentNamesThePubkyAsBitkitDoes() async {
        world.ring = { [world] url in world.approve(url) }

        let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: String(Self.pubky.dropFirst(5)))

        XCTAssertEqual(ending, .signedIn)
        XCTAssertEqual(world.enrollment?.identity, Self.pubky)
        await waitForAcknowledgment()
    }

    func testAFolderTheUserDeclinedInRingKeepsNobodyFromSigningIn() async {
        let (record, history, sales) = ("/pub/pubky-dispatch/v1/apps/a1.json:rw", "/pub/history/:rw", "/pub/sales/:rw")
        let cases = [
            ([record, history, sales], true), ([sales, record], true), ([record], true), ([history, sales], false),
            ([record, "/pub/other/:rw"], false), ([record, "/pub/history/:r"], false), ([], false),
        ]
        for (granted, isSignedIn) in cases {
            let world = World()
            world.capabilities = [record, history, sales].joined(separator: ",")
            world.granted = granted.joined(separator: ",")
            let signIn = PaykitRingSignIn(calls: world.calls())
            world.ring = { url in
                world.approve(url)
                _ = try? await signIn.receive(world.returnLink(url, "x-success"))
            }

            let ending = await signIn.signIn(pubky: Self.pubky)

            XCTAssertEqual(ending, isSignedIn ? .signedIn : .failed, "\(granted)")
            XCTAssertEqual(world.revoked, isSignedIn ? [] : ["session-s1"], "\(granted)")
        }
    }

    func testAnApprovalCountsFromRingsGrantUntilTheAppIsInstalled() async throws {
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        let ending = await signIn.signIn(pubky: Self.pubky)
        XCTAssertEqual(ending, .signedIn)
        await waitForAcknowledgment()
        var state = try XCTUnwrap(world.requests.values.first)
        let receipt = PaykitRingSignInState.Receipt(progress: Data([1]), retryAtMs: nil)
        let steps: [(PaykitRingSignInState.Step, Bool)] = [
            (.waiting, false), (.granted(session: "s"), true), (.accepted(session: "s", receipt: receipt), true),
            (.acknowledging(receipt), false),
        ]
        for (step, expected) in steps {
            state.step = step
            world.saved = state
            let isApproved = try await (signIn.isApproved(for: Self.pubky), signIn.isApproved(for: Self.otherPubky))
            XCTAssertEqual(isApproved.0, expected, "\(step)")
            XCTAssertFalse(isApproved.1)
        }
        world.saved = nil
        let isApproved = try await signIn.isApproved(for: Self.pubky)
        XCTAssertFalse(isApproved)
    }

    func testTheRequestIsSavedBeforeRingOpensAndNothingListensMeanwhile() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.ring = { [world] url in
            XCTAssertNotNil(world.saved)
            XCTAssertEqual(world.cancelledRequests, ["request-s1"], "Only the listener Bitkit starts once Ring is open takes the grant")
            _ = try? await signIn.receive(world.returnLink(url, "x-cancel"))
        }

        _ = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(world.openedLinks.count, 1)
    }

    func testACancelInRingEndsTheSignInAndLeavesNothing() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.ring = { [world] url in _ = try? await signIn.receive(world.returnLink(url, "x-cancel")) }
        let start = world.now

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .cancelled)
        XCTAssertLessThanOrEqual(world.now.timeIntervalSince(start), 5)
        XCTAssertNil(world.saved)
        XCTAssertNil(world.enrollment)
        XCTAssertFalse(world.hasPendingStore)
    }

    func testAnApprovalOnTheRelayWinsOverTheReturnLink() async {
        for (name, code) in [("x-cancel", nil), ("x-error", "dispatch-refused/request"), ("x-error", "AUTH_ERROR")] {
            let world = World()
            let signIn = PaykitRingSignIn(calls: world.calls())
            world.ring = { url in
                world.approve(url)
                _ = try? await signIn.receive(world.returnLink(url, name, code: code))
            }

            let ending = await signIn.signIn(pubky: Self.pubky)

            XCTAssertEqual(ending, .signedIn, "\(name) \(code ?? "")")
        }
    }

    func testARefusalIsFinal() async {
        for code in ["other-pubky", "managed-by-app", "first-account-present", "request", "link", "other-signer", "from-a-later-ring"] {
            let world = World()
            let signIn = PaykitRingSignIn(calls: world.calls())
            world.ring = { url in _ = try? await signIn.receive(world.returnLink(url, "x-error", code: "dispatch-refused/\(code)")) }

            let ending = await signIn.signIn(pubky: Self.pubky)

            XCTAssertEqual(ending, .failed, code)
            XCTAssertNil(world.saved, code)
            XCTAssertFalse(world.hasPendingStore, code)
            let resumed = await signIn.resume()
            XCTAssertNil(resumed, code)
        }
    }

    func testAFailedApprovalEndsTheWaitButASecondOneInRingStillSignsIn() async throws {
        for code in ["AUTH_FAILED", "AUTH_ERROR", "dispatch-refused/first-enrollment-held", "SOMETHING_NEW"] {
            let world = World()
            let signIn = PaykitRingSignIn(calls: world.calls())
            world.ring = { url in _ = try? await signIn.receive(world.returnLink(url, "x-error", code: code)) }

            let failed = await signIn.signIn(pubky: Self.pubky)
            XCTAssertEqual(failed, .failed, code)
            XCTAssertNotNil(world.saved, code)
            XCTAssertTrue(world.cancelledRequests.contains("request-s1"), "\(code): nothing takes the grant while Bitkit doesn't wait")

            let url = try XCTUnwrap(world.openedLinks.first)
            world.approve(url)
            let isOurs = try await signIn.receive(world.returnLink(url, "x-success"))
            XCTAssertTrue(isOurs, code)
            let resumed = await signIn.resume()

            XCTAssertEqual(resumed?.pubky, Self.pubky, code)
            XCTAssertEqual(resumed?.ending, .signedIn, code)
        }
    }

    func testAnApprovalRingKeepsIsWaitedForUpToAnHour() async {
        for code in ["dispatch-pending/retry", "dispatch-pending/clock", "dispatch-pending/unconfirmed", "dispatch-pending/later"] {
            let world = World()
            let signIn = PaykitRingSignIn(calls: world.calls())
            world.ring = { url in
                _ = try? await signIn.receive(world.returnLink(url, "x-error", code: code))
                world.after(50 * 60) { world.approve(url) }
            }

            let ending = await signIn.signIn(pubky: Self.pubky)

            XCTAssertEqual(ending, .signedIn, code)
        }
    }

    func testARequestNobodyAnswersEndsAfterAnHour() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let start = world.now

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .cancelled, "As when Ring closes a request by itself")
        XCTAssertEqual(world.now.timeIntervalSince(start), 60 * 60, accuracy: 60)
        XCTAssertNil(world.saved)
    }

    func testAnApprovalRingKeptThatNeverComesFails() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.ring = { [world] url in _ = try? await signIn.receive(world.returnLink(url, "x-error", code: "dispatch-pending/retry")) }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .failed)
        XCTAssertNil(world.saved)
    }

    func testRingNotInstalledFailsAndLeavesNothing() async {
        world.isRingInstalled = false

        let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .failed)
        XCTAssertNil(world.saved)
        XCTAssertFalse(world.hasPendingStore)
    }

    func testAReturnWithoutAnApprovalOnTheRelayFailsSoon() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.ring = { [world] url in _ = try? await signIn.receive(world.returnLink(url, "x-success")) }
        let start = world.now

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .failed)
        XCTAssertLessThanOrEqual(world.now.timeIntervalSince(start), 90)
        XCTAssertNil(world.saved)
    }

    func testAnApprovalSignsInWithoutAReturn() async {
        world.ring = { [world] url in world.after(20) { world.approve(url) } }

        let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
    }

    // MARK: - What Ring sent

    func testAnotherPubkysGrantIsSignedOutAndEnrollsNothing() async {
        world.ring = { [world] url in world.approve(url, as: Self.otherPubky) }

        let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .failed)
        XCTAssertEqual(world.revoked, ["session-s1"])
        XCTAssertEqual(world.acceptedIdentities, [])
        XCTAssertNil(world.enrollment)
        XCTAssertNil(world.saved)
    }

    func testAGrantWhoseApprovalTheRelayDroppedIsSignedOut() async {
        let launch = Launch()
        world.ring = { [world] url in world.approve(url, sendsApproval: false) }

        let ending = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .failed)
        XCTAssertNil(world.saved)
        XCTAssertNil(world.enrollment)
        await world.settle { !world.revoked.isEmpty }
        XCTAssertEqual(world.revoked, ["session-s1"])
    }

    func testARelayThatFailsForAWhileIsAskedAgain() async {
        world.approvalFailures = [.Unavailable, .Server(status: 503, retryAfterMs: 1000)]
        world.ring = { [world] url in world.approve(url) }

        let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
    }

    func testAnInstallThatCouldNotFinishGoesOnLaterWithoutRing() async {
        let failures: [Error] = [WalletError.Storage(failure: .Unavailable), StorageError.Unavailable, CocoaError(.fileWriteUnknown)]
        for failure in failures {
            let world = World()
            world.installFailures = [failure]
            world.ring = { url in world.approve(url) }
            let signIn = PaykitRingSignIn(calls: world.calls())

            let failed = await signIn.signIn(pubky: Self.pubky)
            let resumed = await signIn.resume()

            XCTAssertEqual(failed, .failed, "\(failure)")
            XCTAssertEqual(resumed?.ending, .signedIn, "\(failure)")
            XCTAssertEqual(world.openedLinks.count, 1, "\(failure)")
            XCTAssertEqual(world.acceptedIdentities.count, 1, "\(failure)")
            XCTAssertEqual(world.revoked, [], "\(failure)")
        }
    }

    /// The user stayed in Ring, or came back later, and took back there what Bitkit hadn't used yet.
    func testAnApprovalRingTookBackBeforeBitkitUsedItInstallsNothing() async {
        for closedAt in [nil, .accept, .install] as [Step?] {
            let world = World()
            world.ring = { url in world.approve(url) }
            var calls = world.calls()
            var ending: PaykitRingSignIn.Ending?
            if let closedAt {
                let launch = Launch()
                launch.killAt = closedAt
                _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
                XCTAssertNotNil(world.saved?.unusedSession)
                calls = world.calls()
                world.answers = [.success(false)]
                ending = await PaykitRingSignIn(calls: calls).resume()?.ending
            } else {
                world.answers = [.success(false)]
                ending = await PaykitRingSignIn(calls: calls).signIn(pubky: Self.pubky)
            }

            let name = closedAt.map { "\($0)" } ?? "On the relay"
            XCTAssertEqual(ending, .failed, name)
            XCTAssertEqual(world.ended, [Self.pubky], name)
            XCTAssertEqual(world.installs, 0, name)
            XCTAssertNil(world.enrollment, name)
            XCTAssertNil(world.saved, name)
            XCTAssertFalse(world.hasPendingStore, name)
        }
    }

    func testAnApprovalWaitsUntilTheHomeserverSaysWhetherItStands() async {
        let unproven = PubkyError.Identity(reason: "restore Pubky grant before revocation (HTTP 401)")
        for failure in [PubkyError.Transport(reason: "offline"), unproven] {
            let world = World()
            world.ring = { url in world.approve(url) }
            world.answers = [.failure(failure), .failure(failure)]
            let signIn = PaykitRingSignIn(calls: world.calls())

            let asked = await signIn.signIn(pubky: Self.pubky)
            let again = await signIn.resume()

            XCTAssertEqual(asked, .failed)
            XCTAssertEqual(again?.ending, .failed)
            XCTAssertEqual(world.saved?.step, .granted(session: "session-s1"))
            XCTAssertEqual(world.installs, 0)
            XCTAssertEqual(world.ended, [])
            XCTAssertEqual(world.revoked, [])

            let answered = await signIn.resume()
            XCTAssertEqual(answered?.ending, .signedIn)
            XCTAssertEqual(world.askedSessions, Array(repeating: "session-s1", count: 3), "Once for each try")
            XCTAssertEqual(world.openedLinks.count, 1)
        }
    }

    func testASignInThatStillNamesARemovedAppIsNotGoneOnWith() async {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        _ = await signIn.signIn(pubky: Self.pubky)

        await signIn.end(appId: Data([0xB2]))
        let isOpenForAnotherApp = await signIn.isOpen(for: Self.pubky)
        XCTAssertTrue(isOpenForAnotherApp, "Another app's removal leaves it")

        await signIn.end(appId: Data([0xA1]))
        let resumed = await signIn.resume()
        XCTAssertNil(resumed)
        XCTAssertNil(world.saved)

        let again = await signIn.signIn(pubky: Self.pubky)
        XCTAssertEqual(again, .signedIn)
        XCTAssertEqual(world.openedLinks.count, 2, "Ring is asked for a new approval")
        XCTAssertEqual(Set(world.requests.values.map(\.reference)).count, 2, "With a new reference")
    }

    func testAnUnexpectedFailureEndsTheRequest() async {
        var calls = world.calls()
        calls.awaitGrant = { _, _ in throw PubkyError.AuthFailed(reason: "not a grant") }

        let ending = await PaykitRingSignIn(calls: calls).signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .failed)
        XCTAssertTrue(world.cancelledRequests.contains("request-s1"))
        XCTAssertNil(world.saved)
    }

    /// The relay handed the grant out already, so only a new request helps.
    func testAGrantThatCannotBeSavedIsSignedOutAndTheNextTapAsksRingAnew() async {
        for isLeaving in [false, true] {
            let world = World()
            world.failures[.saveGrant] = Bitkit.KeychainError.failedToSave
            world.ring = { url in world.approve(url) }
            let signIn = isLeaving ? leavingAtTheGrant(world) : PaykitRingSignIn(calls: world.calls())

            let failed = await signIn.signIn(pubky: Self.pubky)

            XCTAssertEqual(failed, isLeaving ? .cancelled : .failed)
            XCTAssertEqual(world.revoked, ["session-s1"])
            XCTAssertNil(world.saved)
            XCTAssertFalse(world.hasPendingStore)

            let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky)

            XCTAssertEqual(ending, .signedIn)
            XCTAssertEqual(world.enrollment?.ringSession, "session-s2")
        }
    }

    func testASignInWhoseStoreIsGoneFails() async {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        _ = await signIn.signIn(pubky: Self.pubky)
        world.hasPendingStore = false

        let resumed = await signIn.resume()

        XCTAssertEqual(resumed?.ending, .failed)
        XCTAssertNil(world.enrollment)
        XCTAssertNil(world.saved)
        await world.settle { !world.revoked.isEmpty }
        XCTAssertEqual(world.revoked, ["session-s1"])
    }

    // MARK: - Return links

    func testOnlyTheWaitingSignInsOwnReturnLinkCounts() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.ring = { [world] url in
            guard let nonce = world.saved?.returnNonce else { return XCTFail("no saved request") }
            for link in [
                "bitkit://paykit-ring/cancel",
                "bitkit://paykit-ring/cancel?nonce=",
                "bitkit://paykit-ring/cancel?nonce=\(nonce)0",
                "bitkit://paykit-ring/cancel?nonce=\(nonce)&nonce=\(nonce)",
                "bitkit://paykit-ring/other?nonce=\(nonce)",
                "bitkit://other/cancel?nonce=\(nonce)",
                "other://paykit-ring/cancel?nonce=\(nonce)",
            ] {
                let isOurs = await signIn.receive(URL(string: link)!)
                XCTAssertFalse(isOurs, link)
            }
            world.after(10) { world.approve(url) }
        }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
    }

    func testTheSameReturnLinkTwiceSignsInOnce() async throws {
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.ring = { [world] url in
            world.approve(url)
            for _ in 0 ..< 2 {
                _ = try? await signIn.receive(world.returnLink(url, "x-success"))
            }
        }
        _ = await signIn.signIn(pubky: Self.pubky)
        await waitForAcknowledgment()

        let isOurs = try await signIn.receive(world.returnLink(XCTUnwrap(world.openedLinks.first), "x-success"))
        let resumed = await signIn.resume()

        XCTAssertFalse(isOurs)
        XCTAssertNil(resumed)
        XCTAssertEqual(world.installs, 1)
    }

    func testASignInForAnotherPubkyEndsTheOneBeforeAndItsReturnLink() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let second = expectation(description: "second sign-in")
        world.ring = { [world] url in
            guard world.openedLinks.count == 1 else {
                let isOurs = try? await signIn.receive(world.returnLink(world.openedLinks[0], "x-cancel"))
                XCTAssertEqual(isOurs, false)
                world.after(10) { world.approve(url, as: Self.otherPubky) }
                return
            }
            Task {
                let ending = await signIn.signIn(pubky: Self.otherPubky)
                XCTAssertEqual(ending, .signedIn)
                second.fulfill()
            }
            await world.settle { world.saved == nil }
        }

        let first = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(first, .cancelled)
        await fulfillment(of: [second], timeout: 10)
        XCTAssertEqual(world.enrollment?.ringSession, "session-s2")
        XCTAssertEqual(world.installs, 1)
    }

    // MARK: - Leaving the wait

    /// Leaves the wait of `signIn` after `seconds`, as the user does with Back, from the screen that shows `visit`.
    private func leave(_ signIn: PaykitRingSignIn, after seconds: TimeInterval, visit: PaykitOpenAttempt? = nil) -> XCTestExpectation {
        let left = expectation(description: "left")
        world.after(seconds) {
            Task {
                if let visit {
                    await signIn.pause(visit)
                } else {
                    await signIn.pause()
                }
                left.fulfill()
            }
            // The wait ends at its next look, which this lets run.
            await self.world.settle { !self.world.cancelledRequests.isEmpty }
        }
        return left
    }

    func testChoosingThePubkyAgainAfterLeavingReopensRingWithTheSameLink() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)

        let first = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)

        XCTAssertEqual(first, .cancelled)
        XCTAssertNotNil(world.saved)
        XCTAssertTrue(world.hasPendingStore)
        let isOpen = await signIn.isOpen(for: Self.pubky)
        let isOtherOpen = await signIn.isOpen(for: Self.otherPubky)
        XCTAssertTrue(isOpen)
        XCTAssertFalse(isOtherOpen)

        world.ring = { [world] url in world.approve(url) }
        let second = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(second, .signedIn)
        XCTAssertEqual(world.openedLinks.count, 2)
        XCTAssertEqual(world.openedLinks.first, world.openedLinks.last)
        XCTAssertEqual(world.enrollment?.ringSession, "session-s1")
        XCTAssertEqual(world.installs, 1)
    }

    /// The user closed Ring without an answer and taps the row that waits.
    func testATapWhileRingHasNotAnsweredOpensItAgainWithTheSameRequest() async throws {
        XCTAssertTrue(PubkyChoiceView.isRowEnabled(Self.pubky, adopting: Self.pubky, hasIdentity: false))
        XCTAssertFalse(PubkyChoiceView.isRowEnabled(Self.otherPubky, adopting: Self.pubky, hasIdentity: false))
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.after(30) { [world] in
            try? await signIn.reopenRing(for: Self.otherPubky)
            XCTAssertEqual(world.openedLinks.count, 1, "Nothing waits for that one")
            world.ring = { url in world.approve(url) }
            try? await signIn.reopenRing(for: Self.pubky)
        }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
        XCTAssertEqual(world.openedLinks.count, 2)
        XCTAssertEqual(world.openedLinks.first, world.openedLinks.last)
        XCTAssertEqual(world.requests.count, 1)

        try await signIn.reopenRing(for: Self.pubky)
        XCTAssertEqual(world.openedLinks.count, 2, "Ring has answered")
    }

    /// A sign-in the user leaves in the moment its grant arrives.
    private func leavingAtTheGrant(
        _ world: World,
        changing change: (inout PaykitRingSignInCalls) -> Void = { _ in },
        whileLeaving: @escaping (PaykitRingSignIn) async -> Void = { _ in }
    ) -> PaykitRingSignIn {
        var calls = world.calls()
        change(&calls)
        let awaitGrant = calls.awaitGrant
        var signIn: PaykitRingSignIn?
        calls.awaitGrant = { id, seconds in
            let grant = try await awaitGrant(id, seconds)
            Task { [signIn] in await signIn?.pause() }
            await world.settle { world.cancelledRequests.contains(id) }
            if let signIn {
                await whileLeaving(signIn)
            }
            return grant
        }
        let leaving = PaykitRingSignIn(calls: calls)
        signIn = leaving
        return leaving
    }

    func testAnApprovalInTheMomentOfLeavingIsKeptForRingsReturn() async throws {
        world.ring = { [world] url in world.approve(url) }
        let signIn = leavingAtTheGrant(world)

        let left = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(left, .cancelled)
        XCTAssertEqual(world.revoked, [])
        XCTAssertEqual(world.saved?.step, .granted(session: "session-s1"))
        let isOurs = try await signIn.receive(world.returnLink(XCTUnwrap(world.openedLinks.first), "x-success"))
        XCTAssertTrue(isOurs)
        let resumed = await signIn.resume()
        XCTAssertEqual(resumed?.ending, .signedIn)
        XCTAssertEqual(world.openedLinks.count, 1)
    }

    func testGoingOnWhileALeftWaitStillSavesItsGrantUsesThatGrant() async {
        for tapsAgain in [false, true] {
            let world = World()
            world.ring = { url in
                if world.openedLinks.count == 1 {
                    world.approve(url)
                }
            }
            var next: Task<PaykitRingSignIn.Ending?, Never>?
            let signIn = leavingAtTheGrant(world, whileLeaving: { signIn in
                next = Task { tapsAgain ? await signIn.signIn(pubky: Self.pubky) : await signIn.resume()?.ending }
                // Lets it go as far as it can before the grant is there.
                await world.settle { false }
            })

            let left = await signIn.signIn(pubky: Self.pubky)
            let ending = await next?.value

            XCTAssertEqual(left, .cancelled)
            XCTAssertEqual(ending, .signedIn, "Taps again: \(tapsAgain)")
            XCTAssertEqual(world.openedLinks.count, 1, "Ring answered already")
            XCTAssertEqual(world.enrollment?.ringSession, "session-s1")
            XCTAssertEqual(world.revoked, [])
        }
    }

    func testATapWhileALeftWaitDoesNotEndKeepsItsGrantForLater() async {
        world.ring = { [world] url in world.approve(url) }
        let (held, release) = AsyncStream<Void>.makeStream()
        var next: Task<PaykitRingSignIn.Ending, Never>?
        let isLeaving = expectation(description: "leaving")
        let signIn = leavingAtTheGrant(world, whileLeaving: { signIn in
            next = Task { await signIn.signIn(pubky: Self.pubky) }
            isLeaving.fulfill()
            for await _ in held {}
        })
        let first = Task { await signIn.signIn(pubky: Self.pubky) }
        await fulfillment(of: [isLeaving], timeout: 10)

        let ending = await next?.value
        release.finish()
        let left = await first.value

        XCTAssertEqual(ending, .failed)
        XCTAssertEqual(left, .cancelled)
        XCTAssertEqual(world.openedLinks.count, 1)
        XCTAssertEqual(world.saved?.step, .granted(session: "session-s1"))
        let resumed = await signIn.resume()
        XCTAssertEqual(resumed?.ending, .signedIn)
    }

    func testAReturnNobodyWaitedForDoesNotEndTheNextTry() async throws {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)
        try await signIn.receive(world.returnLink(XCTUnwrap(world.openedLinks.first), "x-cancel"))
        world.ring = { [world] url in world.after(10) { world.approve(url) } }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
    }

    func testAnInvalidPubkyLeavesTheOpenSignInAlone() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)
        let saved = world.saved

        let ending = await signIn.signIn(pubky: "not a pubky")

        XCTAssertEqual(ending, .failed)
        XCTAssertNotNil(saved)
        XCTAssertEqual(world.saved, saved)
        XCTAssertTrue(world.hasPendingStore)
    }

    func testLeavingTheScreenThatAskedEndsNothingBitkitGoesOnWithByItself() async throws {
        let visit = PaykitOpenAttempt()
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30, visit: visit)
        let leaving = await signIn.signIn(pubky: Self.pubky, visit: visit)
        await fulfillment(of: [left], timeout: 10)
        XCTAssertEqual(leaving, .cancelled)

        let url = try XCTUnwrap(world.openedLinks.last)
        world.after(10) { Task { await signIn.pause(visit) } }
        world.after(30) { [world] in world.approve(url) }
        let resumed = await signIn.resume()
        XCTAssertEqual(resumed?.ending, .signedIn)
    }

    /// The sign-in is still open then, so a shop that waits for it keeps its turn.
    func testAResumeThatIsLeftSaysNothingAboutHowTheSignInEnded() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)
        let leftAgain = leave(signIn, after: 30)

        let resumed = await signIn.resume()

        await fulfillment(of: [leftAgain], timeout: 10)
        XCTAssertNil(resumed)
        let isOpen = await signIn.isOpen(for: Self.pubky)
        XCTAssertTrue(isOpen)
    }

    /// A sign-out cut short took the key: what Ring approves now would link the pubky from Ring.
    func testARequestForBitkitsOwnPubkyEndsOnceThatPubkyIsGone() async throws {
        world.isOwnPubky = true
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky, isOfOwnPubky: true)
        await fulfillment(of: [left], timeout: 10)
        try world.approve(XCTUnwrap(world.openedLinks.first))
        world.isOwnPubky = false

        let isOpen = await signIn.isOpen(for: Self.pubky)
        let resumed = await signIn.resume()

        XCTAssertFalse(isOpen)
        XCTAssertNil(resumed)
        XCTAssertNil(world.saved)
        XCTAssertNil(world.enrollment)
        XCTAssertEqual(world.installs, 0)
    }

    func testRingsApprovalOfBitkitsOwnPubkyWaitsWhileItsKeyCantBeRead() async throws {
        world.isOwnPubky = true
        world.isRingsPubky = true
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        _ = await signIn.signIn(pubky: Self.pubky, isOfOwnPubky: true)
        let approved = try XCTUnwrap(world.saved)
        world.isOwnKeyUnreadable = true

        let asked = await signIn.signIn(pubky: Self.pubky, isOfOwnPubky: true)
        let resumed = await signIn.resume()

        XCTAssertEqual(asked, .failed)
        XCTAssertEqual(resumed?.ending, .failed)
        XCTAssertEqual(world.saved, approved)
        XCTAssertEqual(world.revoked, [])

        world.isOwnKeyUnreadable = false
        let again = await signIn.resume()
        XCTAssertEqual(again?.ending, .signedIn)
        XCTAssertEqual(world.installs, 1)
    }

    func testRingsApprovalOfBitkitsOwnPubkyWaitsWhileRingsRecordsCantBeRead() async throws {
        world.isOwnPubky = true
        world.isRingsPubky = true
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        _ = await signIn.signIn(pubky: Self.pubky, isOfOwnPubky: true)
        let approved = try XCTUnwrap(world.saved)
        world.areRingsRecordsUnreadable = true
        world.mayTakeWallet = false

        let resumed = await signIn.resume()

        XCTAssertEqual(resumed?.ending, .failed)
        XCTAssertEqual(world.saved, approved)
        XCTAssertEqual(world.revoked, [])

        world.areRingsRecordsUnreadable = false
        let again = await signIn.resume()
        XCTAssertEqual(again?.ending, .signedIn)
        XCTAssertEqual(world.installs, 1)
    }

    /// Each look reads the note anew, and one that finds it locked doesn't say that Ring signs no longer.
    func testRingsApprovalOfBitkitsOwnPubkyWaitsWhileWhoSignsCantBeRead() async throws {
        let savedReference = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        defer { AdoptedPubkyReference.current = savedReference }
        try isolateKeychain(.pubkySecretKey, .paykitEnrollment, .paykitRingNote)
        let secretKeyHex = String(repeating: "01", count: 32)
        let own = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        try Keychain.upsert(key: .pubkySecretKey, data: Data(secretKeyHex.utf8))
        let record: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: SharedPubkyKeychain.service,
            kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
            kSecAttrAccount as String: "\(SharedPubkyKeychain.ringSourceApp):\(own.dropFirst("pubky".count))",
        ]
        SecItemDelete(record as CFDictionary)
        XCTAssertEqual(SecItemAdd(record.merging([kSecValueData as String: Data([1])]) { $1 } as CFDictionary, nil), errSecSuccess)
        defer { SecItemDelete(record as CFDictionary) }
        PaykitRingNote.update(own) { $0.isSignedElsewhere = true }
        for failing in 1 ... 4 {
            let world = World()
            world.installFailures = [WalletError.Storage(failure: .Unavailable)]
            world.ring = { url in world.approve(url, as: own) }
            var calls = world.calls()
            calls.mayTakeWallet = { try PaykitRingWallet.mayTakeWallet(for: $0) }
            let signIn = PaykitRingSignIn(calls: calls)
            let asked = await signIn.signIn(pubky: own)
            XCTAssertEqual(asked, .failed)
            let approved = try XCTUnwrap(world.saved)

            let reads = OSAllocatedUnfairLock(initialState: 0)
            let resumed = await PaykitRingNote.$stored.withValue({
                let read = reads.withLock {
                    $0 += 1
                    return $0
                }
                guard read != failing else { throw Bitkit.KeychainError.failedToLoad }
                return try Keychain.load(key: .paykitRingNote)
            }) { await signIn.resume() }

            XCTAssertGreaterThanOrEqual(reads.withLock { $0 }, failing)
            XCTAssertEqual(world.revoked, [], "Read \(failing)")
            // The first look only says whether to go on, and each step after it looks again.
            if failing > 1 {
                XCTAssertEqual(resumed?.ending, .failed, "Read \(failing)")
                XCTAssertEqual(world.saved, approved, "Read \(failing)")
                let again = await signIn.resume()
                XCTAssertEqual(again?.ending, .signedIn, "Read \(failing)")
            } else {
                XCTAssertEqual(resumed?.ending, .signedIn, "Read \(failing)")
            }
            XCTAssertEqual(world.installs, 1, "Read \(failing)")
            XCTAssertEqual(world.openedLinks.count, 1, "Read \(failing)")
        }
    }

    /// The approval may be what can't be read, and a new request would end it.
    func testATapGoesOnWithRingsApprovalOnceTheSavedSignInCanBeReadAgain() async throws {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        _ = await signIn.signIn(pubky: Self.pubky)
        let approved = try XCTUnwrap(world.saved)
        world.savedReadFailures = [Bitkit.KeychainError.failedToLoad]

        let failed = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(world.saved, approved)
        XCTAssertEqual(world.revoked, [])
        XCTAssertTrue(world.hasPendingStore)

        let again = await signIn.signIn(pubky: Self.pubky)
        XCTAssertEqual(again, .signedIn)
        XCTAssertEqual(world.openedLinks.count, 1)
        XCTAssertEqual(world.installs, 1)
    }

    /// It reads the same every time, so waiting for it would keep the user out for good.
    func testASavedSignInThatMakesNoSenseGivesWayToANewOne() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)
        let damaged = Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged"))
        world.savedReadFailures = [damaged, damaged]
        world.ring = { [world] url in world.approve(url) }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
        XCTAssertEqual(world.enrollment?.ringSession, "session-s2")
    }

    // MARK: - A question nobody tapped for

    /// Between the question and Ring's opening the request is made with the homeserver, and the user goes on meanwhile.
    @MainActor
    func testRingDoesNotOpenByItselfOnceTheUserLeftOrTappedWhileItsRequestWasMade() async throws {
        let savedReference = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        defer { AdoptedPubkyReference.current = savedReference }
        for isTap in [false, true] {
            let world = World()
            let manager = PubkyProfileManager()
            manager.publicKey = Self.pubky
            manager.authState = .authenticated
            let isShown = OSAllocatedUnfairLock(initialState: true)
            let (gate, open) = AsyncStream<Void>.makeStream()
            let tapped = XCTestExpectation(description: "tapped")
            var tap: Task<Void, Never>?
            var calls = world.calls()
            let prepare = calls.prepare
            var whilePreparing: (@MainActor () async -> Void)?
            calls.prepare = { reference, grant in
                await whilePreparing?()
                return try await prepare(reference, grant)
            }
            let signIn = PaykitRingSignIn(calls: calls)
            world.ring = { url in _ = try? await signIn.receive(world.returnLink(url, "x-cancel")) }
            whilePreparing = {
                whilePreparing = nil
                guard isTap else { return isShown.withLock { $0 = false } }
                tap = Task {
                    try? await manager.retryPaykitWallet(
                        start: {
                            tapped.fulfill()
                            for await _ in gate {}
                            return WalletError.NotSigner
                        },
                        askRing: { await signIn.signIn(pubky: $0) },
                        isManagedByRing: { _ in true },
                        isSessionRefused: { false }
                    )
                }
                await self.fulfillment(of: [tapped], timeout: 10)
            }

            _ = try await manager.signInWithRingIdentity(
                pubky: Self.pubky,
                check: { guard isShown.withLock({ $0 }) else { throw CancellationError() } },
                adopt: { _ in nil },
                ownSecretKey: { _ in "key" },
                askAsOwn: { mayAsk in
                    try await manager.retryPaykitWallet(
                        mayAsk: mayAsk,
                        start: { WalletError.NotSigner },
                        askRing: { await signIn.signIn(pubky: $0, mayAsk: mayAsk) },
                        isManagedByRing: { _ in true },
                        isSessionRefused: { false }
                    )
                }
            )
            await manager.ownRingAsk?.value

            XCTAssertTrue(world.steps.contains(.prepare), "Tapped: \(isTap)")
            XCTAssertEqual(world.openedLinks, [], "Tapped: \(isTap)")
            XCTAssertNil(world.saved, "Tapped: \(isTap)")

            open.finish()
            await tap?.value
            XCTAssertEqual(world.openedLinks.count, isTap ? 1 : 0, "The user's own tap opens it")
        }
    }

    func testASavedRequestIsNotReopenedByItselfOnceSomethingElseCameFirst() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)
        let saved = world.saved

        let ending = await signIn.signIn(pubky: Self.pubky, mayAsk: { false })

        XCTAssertEqual(ending, .cancelled)
        XCTAssertEqual(world.openedLinks.count, 1)
        XCTAssertNotNil(saved)
        XCTAssertEqual(world.saved, saved, "The user's next tap goes on with it")
    }

    /// A restart leaves no answer of Paykit's, and a refused enrollment no marker.
    func testRingsApprovalOfBitkitsOwnPubkyIsTakenAfterARestartWhileRingStillSharesIt() async throws {
        world.isOwnPubky = true
        world.isRingsPubky = true
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky, isOfOwnPubky: true)
        await fulfillment(of: [left], timeout: 10)
        try world.approve(XCTUnwrap(world.openedLinks.first))
        world.mayTakeWallet = false

        let resumed = await PaykitRingSignIn(calls: world.calls()).resume()

        XCTAssertEqual(resumed?.ending, .signedIn)
        XCTAssertEqual(world.installs, 1)
    }

    func testASavedRequestNeverReplacesAnAppBitkitSignsForItself() async throws {
        world.isOwnPubky = true
        world.isRingsPubky = true
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky, isOfOwnPubky: true)
        await fulfillment(of: [left], timeout: 10)
        try world.approve(XCTUnwrap(world.openedLinks.first))
        var marker = try PaykitEnrollmentState.fresh(identity: Self.pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        marker.appId = Data([0xB2])
        world.marker = marker

        let resumed = await PaykitRingSignIn(calls: world.calls()).resume()

        XCTAssertNil(resumed)
        XCTAssertNil(world.saved)
        XCTAssertNil(world.enrollment)
        XCTAssertEqual(world.installs, 0)
    }

    /// Until the takeover is over the marker has no app of Bitkit's, which alone would let an approval from before replace the store.
    func testRingsApprovalIsNotTakenWhileBitkitTakesSigningOver() async throws {
        world.isOwnPubky = true
        world.isRingsPubky = true
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky, isOfOwnPubky: true)
        await fulfillment(of: [left], timeout: 10)
        try world.approve(XCTUnwrap(world.openedLinks.first))
        world.isTakingOver = true

        let resumed = await PaykitRingSignIn(calls: world.calls()).resume()

        XCTAssertNil(resumed)
        XCTAssertNil(world.enrollment)
        XCTAssertEqual(world.installs, 0)
    }

    /// The sign-out ended between the retry's check and its request.
    func testARetryOfBitkitsOwnPubkyIsNeverSavedAsASignInOfRingsPubky() async {
        let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky, isOfOwnPubky: true)

        XCTAssertEqual(ending, .cancelled)
        XCTAssertNil(world.saved)
        XCTAssertEqual(world.openedLinks, [])
    }

    func testLeavingBeforeTheWaitBeginsOpensNothingAndKeepsTheSavedRequest() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)
        let saved = world.saved
        let visit = PaykitOpenAttempt()
        visit.end()

        let same = await signIn.signIn(pubky: Self.pubky, visit: visit)
        let other = await signIn.signIn(pubky: Self.otherPubky, visit: visit)

        XCTAssertEqual([same, other], [.cancelled, .cancelled])
        XCTAssertEqual(world.openedLinks.count, 1)
        XCTAssertNotNil(saved)
        XCTAssertEqual(world.saved, saved)
    }

    /// The screen that is left can say so only once the next one has asked Ring.
    func testLeavingLateEndsNoNewerWait() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let earlier = PaykitOpenAttempt()
        world.ring = { [world] url in
            await signIn.pause(earlier)
            world.approve(url)
        }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
    }

    func testLeavingWhileAnEarlierSignInEndsOpensNothing() async {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        _ = await signIn.signIn(pubky: Self.pubky)
        let visit = PaykitOpenAttempt()
        world.whileRevoking = { visit.end() }

        let ending = await signIn.signIn(pubky: Self.otherPubky, visit: visit)

        XCTAssertEqual(ending, .cancelled)
        XCTAssertEqual(world.revoked, ["session-s1"])
        XCTAssertEqual(world.openedLinks.count, 1)
        XCTAssertNil(world.saved)
    }

    /// The older one still ends the sign-in before it when the user leaves, signs out or just taps again.
    func testANewerSignInOutlivesAnOlderOneThatStillWaits() async {
        for change in ["left", "signed out", "tapped again"] {
            let world = World()
            world.installFailures = [WalletError.Storage(failure: .Unavailable)]
            world.ring = { url in world.approve(url) }
            let signIn = PaykitRingSignIn(calls: world.calls())
            _ = await signIn.signIn(pubky: Self.pubky)
            let (olderRuns, olderIsOver) = AsyncStream<Void>.makeStream()
            world.ring = { url in
                guard world.openedLinks.count == 2 else { return world.approve(url, as: Self.otherPubky) }
                for await _ in olderRuns {}
                world.approve(url)
            }
            let visit = PaykitOpenAttempt()
            var newer: Task<PaykitRingSignIn.Ending, Never>?
            world.whileRevoking = {
                world.whileRevoking = {}
                switch change {
                case "left": visit.end()
                case "signed out": await signIn.stop()
                default: break
                }
                newer = Task { await signIn.signIn(pubky: Self.pubky) }
                await world.settle { world.openedLinks.count == 2 }
            }

            let older = await signIn.signIn(pubky: Self.otherPubky, visit: visit)
            olderIsOver.finish()
            let ending = await newer?.value

            XCTAssertEqual(older, .cancelled, change)
            XCTAssertEqual(ending, .signedIn, change)
            XCTAssertEqual(world.openedLinks.count, 2, change)
            XCTAssertEqual(world.enrollment?.identity, Self.pubky, change)
            XCTAssertEqual(world.revoked, ["session-s1"], change)
        }
    }

    func testAnApprovalAfterLeavingGoesOnAtRingsReturn() async throws {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)

        let url = try XCTUnwrap(world.openedLinks.first)
        world.approve(url)
        let isOurs = try await signIn.receive(world.returnLink(url, "x-success"))
        let resumed = await signIn.resume()

        XCTAssertTrue(isOurs)
        XCTAssertEqual(resumed?.ending, .signedIn)
        XCTAssertEqual(world.openedLinks.count, 1)
    }

    func testAnApprovalAfterLeavingGoesOnWithoutRingsReturn() async throws {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let left = leave(signIn, after: 30)
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)

        try world.approve(XCTUnwrap(world.openedLinks.first))
        let resumed = await signIn.resume()

        XCTAssertEqual(resumed?.ending, .signedIn)
        XCTAssertEqual(world.openedLinks.count, 1)
    }

    func testChoosingThePubkyAgainAfterRingAnsweredDoesNotOpenRing() async {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        _ = await signIn.signIn(pubky: Self.pubky)

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
        XCTAssertEqual(world.openedLinks.count, 1)
        XCTAssertEqual(world.installs, 1)
    }

    func testARequestWhoseTimeIsOverIsMadeAnew() async {
        let launch = Launch()
        world.ring = { _ in launch.isAlive = false }
        _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
        await world.wait(61 * 60)
        world.ring = { [world] url in world.approve(url) }

        let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn)
        XCTAssertEqual(world.enrollment?.ringSession, "session-s2")
    }

    // MARK: - Another identity

    func testAnIdentitySetUpMeanwhileKeepsItsWallet() async {
        for isSetUpDuringInstall in [false, true] {
            let world = World()
            let launch = Launch()
            world.mayTakeWallet = isSetUpDuringInstall
            world.ring = { url in world.approve(url) }
            world.whileInstalling = { world.mayTakeWallet = false }

            let ending = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)

            XCTAssertEqual(ending, .failed)
            XCTAssertEqual(world.walletCloses, 0)
            XCTAssertEqual(world.installs, 0)
            XCTAssertNil(world.enrollment)
            XCTAssertNil(world.saved)
            XCTAssertFalse(world.hasPendingStore)
            await world.settle { !world.revoked.isEmpty }
            XCTAssertEqual(world.revoked, ["session-s1"])
        }
    }

    func testASignInThatEndsWhileItInstallsLeavesTheWalletOpen() async {
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.whileInstalling = { [world] in
            Task { await signIn.stop() }
            await world.settle { world.saved == nil }
        }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .cancelled)
        XCTAssertEqual(world.walletCloses, 0, "It may be the next identity's by now")
        XCTAssertNil(world.enrollment)
    }

    /// A sign-out waits for the shutdown for five seconds, as long as the sign-in gets to end its session.
    func testAShutdownClosesTheWalletWhileASignInStillEndsItsSession() async {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let (held, release) = AsyncStream<Void>.makeStream()
        var calls = world.calls()
        calls.revoke = { _ in for await _ in held {} }
        let signIn = PaykitRingSignIn(calls: calls)
        _ = await signIn.signIn(pubky: Self.pubky)
        let closed = expectation(description: "closed")
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" }, close: { _ in closed.fulfill() }, feed: { _, _ in }, removeStore: {}
        ))
        await lifecycle.start()

        let shutdown = Task { await PaykitWalletService.shutDown(signIn, FakeRing().approval(), lifecycle) }
        await fulfillment(of: [closed], timeout: 3)
        await lifecycle.start()
        release.finish()
        await shutdown.value

        let next = await lifecycle.wallet
        XCTAssertNotNil(next, "The identity signed in next keeps its wallet")
    }

    /// The next identity's sign-in deletes the store. A deleted profile's copy goes, and one that stays signed in keeps its store.
    func testASignOutBacksUpTheOpenWalletBeforeItsLastCalls() async {
        for (identityLeaves, appLeaves, expected) in [
            (true, false, ["backup", "endpoints", "close"]), (true, true, ["endpoints", "leave"]), (false, false, ["close"]),
        ] {
            let steps = OSAllocatedUnfairLock(initialState: [String]())
            let note = { @Sendable (step: String) in steps.withLock { $0.append(step) } }
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { _ in "wallet" }, close: { _ in note("close") }, leave: { _ in note("leave") }, feed: { _, _ in }, removeStore: {}
            ))
            await lifecycle.start()

            await PaykitWalletService.shutDown(
                PaykitRingSignIn(calls: world.calls()), FakeRing().approval(), lifecycle, identityLeaves: identityLeaves, appLeaves: appLeaves,
                teardown: { _ in note("endpoints") }, backUp: { note("backup") }
            )

            XCTAssertEqual(steps.withLock { $0 }, expected)
        }
    }

    /// Recovery Mode closes the wallet too, and there the user stays the same.
    func testOnlyAnIdentityThatLeavesTakesBackWhatItPublished() async {
        for identityLeaves in [false, true] {
            let takenBack = OSAllocatedUnfairLock(initialState: [String]())
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { _ in "wallet" }, close: { _ in },
                identityLeaves: { _ in takenBack.withLock { $0.append("lists") } },
                feed: { _, _ in }, removeStore: {}
            ))
            await lifecycle.start()

            await PaykitWalletService.shutDown(
                PaykitRingSignIn(calls: world.calls()),
                FakeRing().approval(),
                lifecycle,
                identityLeaves: identityLeaves
            ) { _ in
                takenBack.withLock { $0.append("endpoints") }
            }

            let wallet = await lifecycle.wallet
            XCTAssertNil(wallet)
            XCTAssertEqual(takenBack.withLock { $0.sorted() }, identityLeaves ? ["endpoints", "lists"] : [])
        }
    }

    /// Each call its server doesn't answer holds up the close for long.
    func testOnlyTheFirstAttemptOfAWipeTakesBackWhatTheWalletSharesOrOpensOneForIt() async {
        for (isOpen, takesBack, expected) in [
            (true, true, ["take back wallet", "close wallet"]), (true, false, ["close wallet"]),
            (false, true, ["open installed", "take back installed", "close installed"]), (false, false, []),
        ] {
            let steps = OSAllocatedUnfairLock(initialState: [String]())
            let note = { @Sendable (step: String) in steps.withLock { $0.append(step) } }
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { _ in "wallet" }, close: { note("close \($0)") }, identityLeaves: { note("lists \($0)") }, feed: { _, _ in },
                removeStore: {}
            ))
            if isOpen {
                await lifecycle.start()
            }

            await PaykitWalletService.shutDownForWipe(
                PaykitRingSignIn(calls: world.calls()), FakeRing().approval(), lifecycle, takesBack: takesBack,
                takeBack: { note("take back \($0)") }, installed: {
                    note("open installed")
                    return "installed"
                }
            )

            XCTAssertEqual(steps.withLock { $0 }, expected, "open \(isOpen), takes back \(takesBack)")
        }
    }

    /// As after a start of the app that the wipe follows at once.
    func testAWipeTakesBackOnceWhatAWalletSharesThatStillOpens() async {
        for (takesBack, expected) in [
            (true, ["opening", "close wallet", "open installed", "take back installed", "close installed"]), (false, ["opening", "close wallet"]),
        ] {
            let steps = OSAllocatedUnfairLock(initialState: [String]())
            let note = { @Sendable (step: String) in steps.withLock { $0.append(step) } }
            let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
                open: { attempt in
                    note("opening")
                    while attempt.isCurrent {
                        await Task.yield()
                    }
                    return "wallet"
                },
                close: { note("close \($0)") }, identityLeaves: { note("lists \($0)") }, feed: { _, _ in }, removeStore: {}
            ))
            let start = Task { await lifecycle.start() }
            while steps.withLock({ $0.isEmpty }) {
                await Task.yield()
            }

            await PaykitWalletService.shutDownForWipe(
                PaykitRingSignIn(calls: world.calls()), FakeRing().approval(), lifecycle, takesBack: takesBack,
                takeBack: { note("take back \($0)") }, installed: {
                    note("open installed")
                    return "installed"
                }
            )
            _ = await start.value

            XCTAssertEqual(steps.withLock { $0 }, expected, "takes back \(takesBack)")
        }
    }

    /// A wipe stops the wallet long before it deletes the store, and one can have opened since.
    func testAWipeTakesBackTheListsOfAWalletThatIsStillOpen() async throws {
        let steps = OSAllocatedUnfairLock(initialState: [String]())
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" }, close: { _ in steps.withLock { $0.append("close") } },
            identityLeaves: { _ in steps.withLock { $0.append("lists") } },
            feed: { _, _ in }, removeStore: { steps.withLock { $0.append("store") } }
        ))
        await lifecycle.start()

        try await PaykitWalletService.wipe(PaykitRingSignIn(calls: world.calls()), FakeRing().approval(), lifecycle)

        XCTAssertEqual(steps.withLock { $0 }, ["lists", "close", "store"])
    }

    /// The close lets the calls that run end first, and one of them can be about to open Ring.
    @MainActor
    func testAShutdownForgetsAShopRingWasAskedForMeanwhile() async throws {
        let ring = FakeRing()
        let shops = ring.approval()
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" },
            close: { _ in
                try? await Task.sleep(for: .milliseconds(50))
                try? await shops.ask(link: shopTestAuthUrl(), pubky: ring.pubky, choice: .init(accountName: "account"))
            },
            feed: { _, _ in }, removeStore: {}
        ))
        await lifecycle.start()

        await PaykitWalletService.shutDown(PaykitRingSignIn(calls: world.calls()), shops, lifecycle)

        XCTAssertEqual(ring.opened.count, 1)
        XCTAssertNil(try ring.state())
    }

    func testASignInLeftOpenEndsOnceAnotherIdentityIsSetUp() async {
        let launch = Launch()
        world.ring = { _ in launch.isAlive = false }
        _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
        world.mayTakeWallet = false

        let resumed = await PaykitRingSignIn(calls: world.calls()).resume()

        XCTAssertNil(resumed)
        XCTAssertNil(world.saved)
        XCTAssertFalse(world.hasPendingStore)
    }

    // MARK: - Kills

    func testAKillAtAnyStepAfterRingOpenedGoesOnAtTheNextLaunch() async {
        for step in [Step.saveGrant, .accept, .saveAcceptance, .install, .saveEnrollment, .adoptStore] {
            for killsAfterStep in [false, true] where step != .saveGrant || killsAfterStep {
                let world = World()
                let launch = Launch()
                launch.killAt = step
                launch.killsAfterStep = killsAfterStep
                world.ring = { url in world.approve(url) }
                _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
                XCTAssertFalse(launch.isAlive, "\(step)")

                let resumed = await PaykitRingSignIn(calls: world.calls()).resume()

                XCTAssertEqual(resumed?.ending, .signedIn, "\(step) after=\(killsAfterStep)")
                XCTAssertEqual(world.enrollment?.ringSession, "session-s1", "\(step) after=\(killsAfterStep)")
                XCTAssertEqual(world.installs, 1, "\(step) after=\(killsAfterStep)")
                XCTAssertEqual(world.openedLinks.count, 1, "The user approves once")
                XCTAssertEqual(world.revoked, [])
            }
        }
    }

    /// The marker names the app already. The opening at the next launch goes on with it, whether or not the homeserver can be asked.
    func testAStoreThatWaitsSinceAKillMovesInWithTheNextOpening() async throws {
        let launch = Launch()
        launch.killAt = .adoptStore
        world.ring = { [world] url in world.approve(url) }
        _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
        let marker = try XCTUnwrap(world.enrollment)
        var installed = marker
        installed.awaitsStore = nil
        XCTAssertTrue(world.hasPendingStore)
        let signIn = PaykitRingSignIn(calls: world.calls())
        func bring(of marker: PaykitEnrollmentState, _ attempt: PaykitOpenAttempt = PaykitOpenAttempt()) async throws -> Bool {
            try await signIn.bringStore(of: marker, attempt: attempt)
        }

        let ended = PaykitOpenAttempt()
        ended.end()
        do {
            _ = try await bring(of: marker, ended)
            XCTFail("Nothing moves in after a sign-out")
        } catch is CancellationError {}
        let isOtherIn = try await bring(of: installed)
        XCTAssertTrue(isOtherIn)
        XCTAssertEqual(world.installs, 0, "A marker whose store is in")

        let isIn = try await bring(of: marker)
        XCTAssertTrue(isIn)
        XCTAssertEqual(world.installs, 1)
        XCTAssertFalse(world.hasPendingStore)

        let resumed = await signIn.resume()
        XCTAssertEqual(resumed?.ending, .signedIn)
        await waitForAcknowledgment()
        XCTAssertEqual(world.installs, 1)
        XCTAssertEqual(world.walletCloses, 1, "Only before the kill")
        XCTAssertEqual(world.askedSessions.count, 1, "Only before the kill")
        XCTAssertEqual(world.enrollment, installed)
        let isStillIn = try await bring(of: marker)
        XCTAssertTrue(isStillIn)
    }

    func testAStoreThatASignInStillBringsIsLeftToIt() async throws {
        let launch = Launch()
        launch.killAt = .adoptStore
        world.ring = { [world] url in world.approve(url) }
        _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
        let marker = try XCTUnwrap(world.enrollment)
        let signIn = PaykitRingSignIn(calls: world.calls())
        var isIn: Bool?
        world.whileInstalling = {
            isIn = try? await signIn.bringStore(of: marker, attempt: PaykitOpenAttempt())
            XCTAssertEqual(self.world.installs, 0)
        }

        let resumed = await signIn.resume()

        XCTAssertEqual(isIn, false, "The opening leaves the wallet closed until then")
        XCTAssertEqual(resumed?.ending, .signedIn)
        XCTAssertEqual(world.installs, 1)
        await waitForAcknowledgment()
    }

    func testAKillWhileRingIsOpenFindsTheApprovalAtTheNextLaunch() async throws {
        let launch = Launch()
        world.ring = { [world] url in
            launch.isAlive = false
            world.approve(url)
        }
        _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)

        let relaunched = PaykitRingSignIn(calls: world.calls())
        let isOurs = try await relaunched.receive(world.returnLink(XCTUnwrap(world.openedLinks.first), "x-success"))
        let resumed = await relaunched.resume()

        XCTAssertTrue(isOurs)
        XCTAssertEqual(resumed?.ending, .signedIn)
    }

    /// The relay hands the grant out once, so only a new approval helps.
    func testAKillBetweenTakingAndSavingTheGrantFailsAndLeavesNothing() async throws {
        let launch = Launch()
        launch.killAt = .takeGrant
        launch.killsAfterStep = true
        world.ring = { [world] url in world.approve(url) }
        _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)

        let relaunched = PaykitRingSignIn(calls: world.calls())
        try await relaunched.receive(world.returnLink(XCTUnwrap(world.openedLinks.first), "x-success"))
        let resumed = await relaunched.resume()

        XCTAssertEqual(resumed?.ending, .failed)
        XCTAssertNil(world.saved)
        XCTAssertNil(world.enrollment)
    }

    func testAKillBeforeRingOpensLeavesNothingToResumeOrIsAskedAgain() async {
        for step in [Step.begin, .prepare] {
            let world = World()
            let launch = Launch()
            launch.killAt = step
            _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)

            let relaunched = PaykitRingSignIn(calls: world.calls())
            let resumed = await relaunched.resume()
            XCTAssertNil(resumed)
            world.ring = { url in world.approve(url) }
            let ending = await relaunched.signIn(pubky: Self.pubky)
            XCTAssertEqual(ending, .signedIn)
        }
    }

    func testAKillBeforeTheRelayIsClearedClearsItAtTheNextLaunchWithoutSigningInAgain() async {
        let launch = Launch()
        launch.killAt = .acknowledge
        world.ring = { [world] url in world.approve(url) }
        let ending = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
        XCTAssertEqual(ending, .signedIn)
        await world.settle { !launch.isAlive }

        let resumed = await PaykitRingSignIn(calls: world.calls()).resume()

        XCTAssertNil(resumed)
        await waitForAcknowledgment()
        XCTAssertNil(world.saved)
        XCTAssertEqual(world.approvals, [:])
        XCTAssertEqual(world.installs, 1)
    }

    // MARK: - Clearing the relay

    func testAnUnfinishedAcknowledgmentGoesOnFromItsLastReceiptAndNotTooEarly() async throws {
        let retryAt = world.now.addingTimeInterval(30)
        let next = DispatchApprovalReceipt(progress: Data([1]), retryAtMs: UInt64(retryAt.timeIntervalSince1970 * 1000))
        world.acknowledgments = [.incomplete(receipt: next, error: .Server(status: 429, retryAfterMs: 30000))]
        world.ring = { [world] url in world.approve(url) }

        let ending = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .signedIn, "The user doesn't wait for the relay")
        await waitForAcknowledgment()
        XCTAssertEqual(world.acknowledged.map(\.receipt.progress), [Data([0]), Data([1])])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(world.acknowledged.last).at, retryAt)
        XCTAssertNil(world.saved)
    }

    // MARK: - Sign-out and wipe

    func testASignOutWhileWaitingEndsTheSignInForGood() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        let signedOut = expectation(description: "signed out")
        world.ring = { [world] url in
            world.after(30) {
                Task {
                    await signIn.stop()
                    signedOut.fulfill()
                }
                await world.settle { world.saved == nil }
                world.approve(url)
            }
        }

        let ending = await signIn.signIn(pubky: Self.pubky)

        await fulfillment(of: [signedOut], timeout: 10)
        XCTAssertEqual(ending, .cancelled)
        XCTAssertNil(world.saved)
        XCTAssertNil(world.enrollment)
        XCTAssertFalse(world.hasPendingStore)
        XCTAssertTrue(world.cancelledRequests.contains("request-s1"))
        let resumed = await signIn.resume()
        XCTAssertNil(resumed)
    }

    func testAWipeWhileTheWalletInstallsBringsNoStoreBack() async {
        let signIn = PaykitRingSignIn(calls: world.calls())
        world.ring = { [world] url in world.approve(url) }
        world.whileInstalling = { [world] in
            Task { await signIn.stop() }
            await world.settle { world.saved == nil }
        }

        let ending = await signIn.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .cancelled)
        XCTAssertEqual(world.installs, 0)
        XCTAssertNil(world.enrollment)
        XCTAssertNil(world.saved)
        await world.settle { !world.revoked.isEmpty }
        XCTAssertEqual(world.revoked, ["session-s1"])
    }

    func testASignOutAfterTheGrantSignsItsSessionOut() async {
        let launch = Launch()
        launch.killAt = .accept
        world.ring = { [world] url in world.approve(url) }
        _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
        XCTAssertEqual(world.saved?.unusedSession, "session-s1")

        await PaykitRingSignIn(calls: world.calls()).stop()

        XCTAssertEqual(world.revoked, ["session-s1"])
        XCTAssertNil(world.saved)
        XCTAssertNil(world.enrollment)
    }

    func testASignInThatEndsRightAfterItsInstallationIsNotReportedAsSignedIn() async {
        for isSignOut in [false, true] {
            let world = World()
            world.ring = { url in world.approve(url) }
            var calls = world.calls()
            let closeWallet = calls.closeWallet
            var signIn: PaykitRingSignIn?
            calls.closeWallet = { then in
                try await closeWallet(then)
                world.cancelledRequests = []
                Task { [signIn] in isSignOut ? await signIn?.stop() : await signIn?.pause() }
                await world.settle { !world.cancelledRequests.isEmpty }
            }
            let ended = PaykitRingSignIn(calls: calls)
            signIn = ended

            let ending = await ended.signIn(pubky: Self.pubky)

            XCTAssertEqual(ending, .cancelled, "Signs out: \(isSignOut)")
            XCTAssertEqual(world.enrollment?.ringSession, "session-s1")
            XCTAssertEqual(world.revoked, [])
            // Only the relay is left to clear, which a sign-out leaves to the relay itself.
            let resumed = await ended.resume()
            XCTAssertNil(resumed)
            await world.settle { world.saved == nil }
            XCTAssertNil(world.saved)
            XCTAssertEqual(world.acknowledged.count, isSignOut ? 0 : 1)
        }
    }

    func testASignOutEndsAnUnusedSessionAlsoWhenTheEnrollmentCannotBeRead() async {
        world.ring = { [world] url in world.approve(url) }
        let signIn = leavingAtTheGrant(world, changing: { calls in
            calls.isInstalled = { _, _ in throw Bitkit.KeychainError.failedToLoad }
        })
        _ = await signIn.signIn(pubky: Self.pubky)
        XCTAssertEqual(world.saved?.step, .granted(session: "session-s1"))

        await signIn.stop()

        XCTAssertEqual(world.revoked, ["session-s1"])
    }

    /// The wallet goes on with that session, though only the save after its installation is missing.
    func testASignOutKeepsTheSessionOfAnInstalledWallet() async {
        for isKilled in [false, true] {
            let world = World()
            let launch = Launch()
            if isKilled {
                launch.killAt = .saveInstalled
            } else {
                world.failures[.saveInstalled] = Bitkit.KeychainError.failedToSave
            }
            world.ring = { url in world.approve(url) }
            _ = await PaykitRingSignIn(calls: world.calls(launch)).signIn(pubky: Self.pubky)
            XCTAssertEqual(world.saved?.unusedSession, "session-s1")

            await PaykitRingSignIn(calls: world.calls()).stop()

            XCTAssertEqual(world.enrollment?.ringSession, "session-s1")
            XCTAssertEqual(world.revoked, [])
            XCTAssertNil(world.saved)
        }
    }

    func testAFailureAfterTheInstallationKeepsItsSession() async {
        struct Unexpected: Error {}
        world.failures[.saveInstalled] = Unexpected()
        world.ring = { [world] url in world.approve(url) }

        _ = await PaykitRingSignIn(calls: world.calls()).signIn(pubky: Self.pubky)
        await world.settle { !world.revoked.isEmpty }

        XCTAssertEqual(world.enrollment?.ringSession, "session-s1")
        XCTAssertEqual(world.revoked, [])
    }

    func testAnEarlierSignOutLeavesTheStoreOfANewerSignIn() async {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let (held, release) = AsyncStream<Void>.makeStream()
        var calls = world.calls()
        calls.revoke = { _ in for await _ in held {} }
        let signIn = PaykitRingSignIn(calls: calls)
        _ = await signIn.signIn(pubky: Self.pubky)
        let earlier = Task { await signIn.stop() }
        await world.settle { world.saved == nil }
        world.ring = { _ in }
        world.cancelledRequests = []
        let left = expectation(description: "left")
        world.after(30) { [world] in
            Task {
                await signIn.pause()
                left.fulfill()
            }
            await world.settle { !world.cancelledRequests.isEmpty }
        }
        _ = await signIn.signIn(pubky: Self.pubky)
        await fulfillment(of: [left], timeout: 10)

        release.finish()
        await earlier.value

        XCTAssertNotNil(world.saved)
        XCTAssertTrue(world.hasPendingStore)
    }

    func testASignOutWhileAnEarlierSignInEndsOpensNothing() async {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        let signIn = PaykitRingSignIn(calls: world.calls())
        _ = await signIn.signIn(pubky: Self.pubky)
        world.whileRevoking = { await signIn.stop() }

        let ending = await signIn.signIn(pubky: Self.otherPubky)

        XCTAssertEqual(ending, .cancelled)
        XCTAssertEqual(world.openedLinks.count, 1)
        XCTAssertNil(world.saved)
        XCTAssertFalse(world.hasPendingStore)
    }

    func testASignOutDeletesASignInThatCouldNotBeDeletedAtFirst() async {
        world.installFailures = [WalletError.Storage(failure: .Unavailable)]
        world.ring = { [world] url in world.approve(url) }
        var calls = world.calls()
        let deleteState = calls.deleteState
        var fails = false
        calls.deleteState = {
            guard !fails else {
                fails = false
                throw KeychainError.failedToDelete
            }
            try deleteState()
        }
        let signIn = PaykitRingSignIn(calls: calls)
        _ = await signIn.signIn(pubky: Self.pubky)
        XCTAssertNotNil(world.saved)
        fails = true

        await signIn.stop()

        XCTAssertFalse(fails)
        XCTAssertNil(world.saved)
        XCTAssertEqual(world.revoked, ["session-s1"])
    }

    func testASignOutWhileTheRequestIsMadeStopsIt() async {
        var calls = world.calls()
        let startGrant = calls.startGrant
        var signIn: PaykitRingSignIn?
        calls.startGrant = { [world] capabilities, key, secret in
            let grant = try await startGrant(capabilities, key, secret)
            Task { [signIn] in await signIn?.stop() }
            // Until the sign-out waits for this call.
            await world.settle { false }
            return grant
        }
        let stopped = PaykitRingSignIn(calls: calls)
        signIn = stopped

        let ending = await stopped.signIn(pubky: Self.pubky)

        XCTAssertEqual(ending, .cancelled)
        XCTAssertEqual(world.steps, [.begin], "Nothing more goes into the store")
        XCTAssertEqual(world.openedLinks, [])
    }

    func testASignOutRightAfterLeavingWaitsForWhatTheLeftOneStillWrites() async {
        let (held, release) = AsyncStream<Void>.makeStream()
        let isWriting = expectation(description: "writing")
        var calls = world.calls()
        let prepare = calls.prepare
        calls.prepare = { reference, grant in
            isWriting.fulfill()
            for await _ in held {}
            return try await prepare(reference, grant)
        }
        let signIn = PaykitRingSignIn(calls: calls)
        let request = Task { await signIn.signIn(pubky: Self.pubky) }
        await fulfillment(of: [isWriting], timeout: 10)

        let leaving = Task { await signIn.pause() }
        await world.settle { false }
        let signOut = Task { await signIn.stop() }
        await world.settle { false }
        release.finish()
        await signOut.value

        let ending = await request.value
        await leaving.value
        XCTAssertEqual(ending, .cancelled)
        XCTAssertEqual(world.steps, [.begin, .prepare])
        XCTAssertFalse(world.hasPendingStore, "Nothing is written after the sign-out")
    }

    func testALeftSignInThatEndsLateKeepsTheRequestOfANewerOne() async {
        let (held, release) = AsyncStream<Void>.makeStream()
        let isLooking = expectation(description: "looking")
        var calls = world.calls()
        let awaitGrant = calls.awaitGrant
        var older: Task<PaykitRingSignIn.Ending, Never>?
        var olderLooks = 0
        var isNewerCancelled: Bool?
        calls.awaitGrant = { [world] id, seconds in
            if id == "request-s1" {
                olderLooks += 1
                if olderLooks == 2 {
                    isLooking.fulfill()
                    for await _ in held {}
                }
            } else if isNewerCancelled == nil {
                release.finish()
                _ = await older?.value
                isNewerCancelled = world.cancelledRequests.contains(id)
            }
            return try await awaitGrant(id, seconds)
        }
        let signIn = PaykitRingSignIn(calls: calls)
        world.ring = { [world] url in
            guard world.openedLinks.count == 1 else { return world.approve(url, as: Self.otherPubky) }
            guard let cancel = try? world.returnLink(url, "x-cancel") else { return XCTFail("No link to return with") }
            await signIn.receive(cancel)
        }
        older = Task { await signIn.signIn(pubky: Self.pubky) }
        await fulfillment(of: [isLooking], timeout: 10)

        let newer = await signIn.signIn(pubky: Self.otherPubky)

        let ending = await older?.value
        XCTAssertEqual(ending, .cancelled)
        XCTAssertEqual(isNewerCancelled, false)
        XCTAssertEqual(newer, .signedIn)
    }
}
