@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

final class PaykitAppApprovalTests: XCTestCase {
    private let secretKeyHex = String(repeating: "11", count: 32)
    private let clientPublicKey = "5jsjx1o6fzu6aeeo697r3i5rx15zq41kikcye8wtwdqm4nb4tryo"
    private let capabilities = "/pub/pubky-dispatch/v1/apps/yyyyyyyyyyyyyyyyyyyyyyyyyy.json:rw"
    private let shop = PaykitShopRequest(AppRequestView(
        appId: Data(repeating: 7, count: 16), clientId: "shop.test", scopes: [.requestLabel(label: "shop-1"), .settlements, .contacts],
        expectedSigner: nil, requestHash: Data(repeating: 9, count: 32)
    ))!

    private func link(relay: String = "https://httprelay.pubky.app/inbox/", _ extraQuery: String = "") -> String {
        "pubkyauth://signin_grant?caps=\(capabilities)&relay=\(relay)&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s" +
            "&cid=shop.test&cpk=\(clientPublicKey)" +
            "&x-pubky-dispatch-claim=pubky-dispatch.v1.approval&x-pubky-dispatch-request=e30\(extraQuery)"
    }

    /// The shop's next link.
    private var otherLink: String {
        link("&n=2")
    }

    private func wallet(
        _ host: FakeAppHost, publicKey: String = FakeAppHost.publicKey, revokeStore: @escaping @Sendable () -> Void = {}
    ) -> PaykitSigningWallet {
        PaykitSigningWallet(host: host, publicKey: publicKey, sign: host.sign, revokeStore: revokeStore)
    }

    private func approval(_ host: FakeAppHost, opensWith: Bool = true, isOpen: Bool = true) -> PaykitAppApproval {
        host.isOpen = isOpen
        host.opensWith = opensWith
        return host.approval(secretKeyHex: secretKeyHex)
    }

    func testNothingSignsWhileARefusalCantBeRead() async throws {
        try isolateKeychain(.paykitEnrollment, .paykitRingNote)
        let approval = approval(FakeAppHost())

        await PaykitRingNote.$stored.withValue({ throw Bitkit.KeychainError.failedToLoad }) {
            do {
                _ = try await approval.open()
                XCTFail("The wallet signed")
            } catch {
                guard case PaykitAppApprovalError.walletUnavailable = error else { return XCTFail("\(error)") }
            }
        }
    }

    // MARK: - in the background

    /// Else a shop whose delivery failed gets a second answer with another account, and the user is told twice how an approval ended.
    func testAWalletThatOpensAgainGoesOnWithTheAnswersAndApprovalsOfTheOneBefore() {
        let host = FakeAppHost()
        let before = wallet(host)
        let key = PaykitShopAnswer.Key(requestHash: Data([1]), claim: .watchOnlyAccountV1)
        before.shopAnswers.withLock { $0[key] = PaykitShopAnswer(accountId: UUID(), sharesUsdt: false, message: Data([2])) }
        XCTAssertTrue(before.progress.beginResume(now: Date(), onlyPending: false))
        before.close()

        let same = PaykitSigningWallet(host: host, publicKey: FakeAppHost.publicKey, sign: host.sign, revokeStore: {}, continuing: before)
        let other = PaykitSigningWallet(host: host, publicKey: "pubkyother", sign: host.sign, revokeStore: {}, continuing: before)

        XCTAssertEqual(same.shopAnswers.withLock { $0[key]?.message }, Data([2]))
        XCTAssertFalse(same.progress.beginResume(now: Date(), onlyPending: false), "An hour goes by between two")
        XCTAssertNil(other.shopAnswers.withLock { $0[key] })
        XCTAssertTrue(other.progress.beginResume(now: Date(), onlyPending: false))
    }

    func testTheBackgroundWaitsForAnApprovalUnderWay() async throws {
        let wallet = wallet(FakeAppHost())
        let ended = OSAllocatedUnfairLock(initialState: [String]())
        let (approved, approve) = AsyncStream<Void>.makeStream()
        let (hasTurn, takesTurn) = AsyncStream<Void>.makeStream()
        let approval = Task {
            await wallet.takeTurn {
                takesTurn.yield()
                for await _ in approved {
                    break
                }
                ended.withLock { $0.append("approval") }
            }
        }
        for await _ in hasTurn {
            break
        }

        let settled = Task {
            await wallet.callsSettled()
            ended.withLock { $0.append("settled") }
        }
        try await Task.sleep(for: .milliseconds(30))
        approve.yield()
        await settled.value
        await approval.value

        XCTAssertEqual(ended.withLock { $0 }, ["approval", "settled"])
    }

    // MARK: - approve

    func testApprovalReviewsThenApprovesOnceWithTheIdentitysKey() async throws {
        let host = FakeAppHost()

        let outcome = try await approval(host).approve(shop, link: link())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(host.calls, ["review", "prepare", "approve"])
        XCTAssertEqual(host.identitySecrets, [secretKeyHex.hexaData, secretKeyHex.hexaData])
        let parameters = try XCTUnwrap(URLComponents(string: XCTUnwrap(host.links.first))?.queryItems)
        XCTAssertEqual(parameters.first { $0.name == "x-pubky-dispatch-request" }?.value, "e30")
    }

    func testFirstShopOpensThePaykitWalletWithoutAsking() async throws {
        let host = FakeAppHost()

        _ = try await approval(host, isOpen: false).approve(shop, link: link())

        XCTAssertEqual(host.calls, ["open", "review", "prepare", "approve"])
    }

    func testNothingIsApprovedWhileThePaykitWalletIsClosed() async {
        let host = FakeAppHost()

        await assertThrows(PaykitAppApprovalError.walletUnavailable) {
            try await self.approval(host, opensWith: false, isOpen: false).approve(self.shop, link: self.link())
        }
        XCTAssertFalse(host.calls.contains("approve"))
    }

    func testNothingIsApprovedWithoutAKeyBitkitHolds() async {
        let host = FakeAppHost()
        var approval = approval(host)
        approval.secretKeyHex = { nil }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { [approval] in try await approval.approve(self.shop, link: self.link()) }
        XCTAssertEqual(host.calls, [])
    }

    func testShopNamingAnotherPubkyIsNotReviewed() async {
        let host = FakeAppHost()

        do {
            _ = try await approval(host).approve(shop, link: link("&spk=\(clientPublicKey)"))
            XCTFail("Expected the request to be refused")
        } catch {
            XCTAssertEqual(error as? PubkyAuthRequestError, .signerMismatch(expectedSigner: clientPublicKey))
        }
        XCTAssertEqual(host.calls, [])
    }

    func testEachOutcomeIsAnsweredAsPaykitGivesIt() async throws {
        for outcome in [AppApprovalOutcome.completed, .pending, .unconfirmed, .dropped] {
            let host = FakeAppHost()
            host.answers = [.success(outcome)]

            let answered = try await approval(host).approve(shop, link: link())

            XCTAssertEqual(answered, outcome)
            XCTAssertEqual(host.calls.filter { $0 == "approve" }.count, 1)
        }
    }

    func testReviewWaitsForTheSignerWithoutAskingAgain() async throws {
        let host = FakeAppHost()
        let busy = WalletError.Storage(failure: .InUse)
        host.reviewErrors = [busy, busy]
        let start = ContinuousClock.now

        let outcome = try await approval(host).approve(shop, link: link())

        XCTAssertEqual(outcome, .completed)
        XCTAssertGreaterThan(ContinuousClock.now - start, .seconds(1.9), "A busy signer is asked once a second")
        XCTAssertEqual(host.calls, Array(repeating: "review", count: 3) + ["prepare", "approve"])
    }

    /// The signer didn't start on it, so the review and the user's yes still count.
    func testABusySignerIsAskedAgainForTheSameApproval() async throws {
        let host = FakeAppHost()
        host.answers = [.failure(WalletError.Storage(failure: .InUse)), .success(.completed)]
        // An earlier link of the shop.
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .unconfirmed)]

        let outcome = try await approval(host).approve(shop, link: link())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(host.calls, ["review", "prepare", "approve", "approve"])
        XCTAssertEqual(host.approvedReviews, [1])
    }

    func testResumeTellsHowAnApprovalWithAStorageErrorEnded() async throws {
        for error in [WalletError.Storage(failure: .Unavailable), .Storage(failure: .Full)] {
            for outcome in [AppApprovalOutcome.completed, .pending, .unconfirmed, .dropped] {
                let host = FakeAppHost()
                await approval(host).resume()
                host.answers = [.failure(error)]
                host.resumeErrors = [WalletError.Storage(failure: .InUse)]
                host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: outcome)]

                let answered = try await approval(host).approve(shop, link: link())

                XCTAssertEqual(answered, outcome)
                // The approval's own call finishes its account.
                XCTAssertEqual(host.calls, ["prepare", "resume", "review", "prepare", "approve", "resume", "resume"])
            }
        }
    }

    func testAnotherAppsApprovalThatEndsMeanwhileIsToldToo() async throws {
        let host = FakeAppHost()
        let other = Data(repeating: 8, count: 16)
        await approval(host).resume()
        host.answers = [.failure(WalletError.Storage(failure: .Full))]
        host.resumed = [
            ResumedAppApproval(appId: other, outcome: .dropped), ResumedAppApproval(appId: shop.appId, outcome: .completed),
        ]
        var ended: [Data] = []
        let subscription = PaykitAppApproval.ended.sink { ended.append($0.appId) }
        defer { subscription.cancel() }

        let outcome = try await approval(host).approve(shop, link: link())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(ended, [other])
    }

    func testRetryAfterAnErrorIsANewReview() async throws {
        for error in [WalletError.Storage(failure: .Full), .Closed, .InvalidInput(field: "app id")] {
            let host = FakeAppHost()
            host.answers = [.failure(error), .success(.completed)]
            let approval = approval(host)

            do {
                _ = try await approval.approve(shop, link: link())
                XCTFail("Expected \(error)")
            } catch let thrown {
                XCTAssertEqual("\(thrown)", "\(error)")
            }
            XCTAssertEqual(host.calls.filter { $0 == "approve" }.count, 1, "The app never taps for the user")

            let outcome = try await approval.approve(shop, link: link())

            XCTAssertEqual(outcome, .completed)
            XCTAssertEqual(host.calls.filter { $0 == "review" }.count, 2)
            XCTAssertEqual(host.approvedReviews, [1, 2])
        }
    }

    @MainActor
    func testScreenLeftAndOpenedAgainApprovesNothingByItself() async throws {
        let host = FakeAppHost()
        host.answers = [.success(.pending), .success(.completed)]
        let approval = approval(host)
        let request = try PubkyAuthRequest.parse(url: link()) { _ in
            AppRequestView(
                appId: self.shop.appId, clientId: "shop.test", scopes: [.requestLabel(label: "shop-1"), .contacts, .settlements],
                expectedSigner: nil, requestHash: Data(repeating: 9, count: 32)
            )
        }
        _ = try await approval.approve(shop, link: link())

        XCTAssertEqual(PubkyAuthApprovalSheet.initialState(for: request), .authorize)
        XCTAssertEqual(host.approvedReviews, [1])

        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]
        let resumed = await approval.resume()
        XCTAssertEqual(resumed.map(\.outcome), [.completed])
        XCTAssertEqual(host.approvedReviews, [1])

        _ = try await approval.approve(shop, link: link())
        XCTAssertEqual(host.approvedReviews, [1, 2])
    }

    func testDroppedApprovalIsReviewedAgainOnlyAtTheNextTap() async throws {
        let host = FakeAppHost()
        host.answers = [.success(.dropped), .success(.completed)]
        let approval = approval(host)

        let dropped = try await approval.approve(shop, link: link())
        await approval.resume()

        XCTAssertEqual(dropped, .dropped)
        XCTAssertEqual(host.calls, ["review", "prepare", "approve", "prepare", "resume"])

        let outcome = try await approval.approve(shop, link: link())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(host.approvedReviews, [1, 2])
    }

    func testLinkPaykitRefusesIsNotApproved() async {
        let host = FakeAppHost()
        host.reviewErrors = [WalletError.InvalidInput(field: "sign-in link relay")]

        do {
            _ = try await approval(host).approve(shop, link: link(relay: "https://relay.test:8443/inbox/"))
            XCTFail("Expected the link to be refused")
        } catch WalletError.InvalidInput(field: "sign-in link relay") {
            XCTAssertEqual(host.calls, ["review"])
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testALinkThatAsksForTheUsersFilesTooIsNotApproved() async {
        let file = GrantPathView(path: "/pub/pubky.app/profile.json", access: .readWrite, purpose: nil)

        for paths in [[file], Self.shopFolders + [file]] {
            let host = FakeAppHost()
            host.grantPaths = paths
            do {
                _ = try await approval(host).approve(shop, link: link())
                XCTFail("Expected the link to be refused")
            } catch {
                XCTAssertEqual(error as? PubkyAuthRequestError, .unsupportedAppRequest)
                XCTAssertEqual(host.calls, ["review"])
            }
        }
    }

    func testALinkWithPaykitsFoldersForTheShopsRightsIsApproved() async throws {
        let host = FakeAppHost()
        host.grantPaths = Self.shopFolders

        let outcome = try await approval(host).approve(shop, link: link())

        XCTAssertEqual(outcome, .completed)
        XCTAssertTrue(host.calls.contains("approve"))
    }

    /// The folders Paykit adds for a shop's rights.
    private static let shopFolders = [
        GrantPathView(
            path: "/priv/paykit/v1/payee/labels/shop/",
            access: .readWrite,
            purpose: "Keep the history of payments received through this app"
        ),
        GrantPathView(path: "/priv/paykit/v1/settlements/", access: .readWrite, purpose: "Keep track of which payments were credited"),
    ]

    func testAWalletThatClosesEndsTheWaitForTheSigner() async {
        let host = FakeAppHost()
        host.reviewErrors = [WalletError.Storage(failure: .InUse)]
        let wallet = wallet(host)
        host.onReview = { wallet.close() }
        var approval = approval(host)
        approval.wallet = { wallet }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { [approval] in try await approval.approve(self.shop, link: self.link()) }
        XCTAssertEqual(host.calls, ["review"])
    }

    // MARK: - One identity in one open wallet

    func testOnlyThePubkyOnTheScreenAndInTheOpenWalletIsSignedFor() async {
        let host = FakeAppHost()
        var approval = approval(host)

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { [approval] in
            try await approval.approve(self.shop, link: self.link(), shownPublicKey: "pubky\(clientPublicKey)")
        }
        approval.wallet = { [wallet = wallet(host, publicKey: "pubky\(clientPublicKey)")] in wallet }
        await assertThrows(PaykitAppApprovalError.walletUnavailable) { [approval] in
            try await approval.approve(self.shop, link: self.link(), shownPublicKey: FakeAppHost.publicKey)
        }
        await approval.resume()

        XCTAssertEqual(host.calls.filter { $0 != "open" }, [])
    }

    func testAWalletOpenedMeanwhileDoesntGoOnWithTheApproval() async {
        let (host, next) = (FakeAppHost(), FakeAppHost())
        let wallets = OSAllocatedUnfairLock(initialState: wallet(host))
        let nextWallet = wallet(next)
        var approval = approval(host)
        approval.wallet = { wallets.withLock { $0 } }
        approval.prepareGrants = { _ in
            wallets.withLock {
                $0.close()
                $0 = nextWallet
            }
        }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { [approval] in try await approval.approve(self.shop, link: self.link()) }

        XCTAssertEqual(host.calls, ["review"])
        XCTAssertEqual(next.calls, [])
    }

    /// A sign-out or wipe closes the wallet and then takes the key away.
    func testAClosingWalletWaitsForTheApprovalAndMakesNoGrantAnymore() async throws {
        let host = FakeAppHost()
        let wallet = wallet(host)
        var approval = approval(host)
        approval.wallet = { wallet }
        let (approving, started) = AsyncStream<Void>.makeStream()
        let (closing, closed) = AsyncStream<Void>.makeStream()
        let order = OSAllocatedUnfairLock(initialState: [String]())
        approval.approveReviewed = { _, _, grants in
            started.finish()
            for await _ in closing {}
            do {
                try await grants.approveGrant(link: "link", clientId: "shop.test", capabilities: "/pub/a/:rw")
            } catch GrantError.NotSent {
                order.withLock { $0.append("no grant") }
            }
            return .pending
        }

        let (running, shopLink) = (approval, link())
        async let outcome = running.approve(shop, link: shopLink)
        for await _ in approving {}
        wallet.close()
        let ended = Task {
            await wallet.callsEnded()
            order.withLock { $0.append("closed") }
        }
        for _ in 0 ..< 100 {
            await Task.yield()
        }
        closed.finish()

        let answered = try await outcome
        await ended.value
        XCTAssertEqual(answered, .pending)
        XCTAssertEqual(order.withLock { $0 }, ["no grant", "closed"])
        XCTAssertFalse(host.calls.contains("grant"))
    }

    /// Without a connection a call can take minutes, and a sign-out or wipe waits only so long.
    func testAClosingWalletWaitsOnlySecondsForACallAndThenTakesTheStoreFromIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-signing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PaykitWalletStore(directory: directory)
        XCTAssertTrue(try store.acquire(namespace: "signer", owner: Data([1])))
        let wallet = wallet(FakeAppHost()) { store.revoke() }
        let (calling, started) = AsyncStream<Void>.makeStream()
        let (answering, answered) = AsyncStream<Void>.makeStream()
        let call = Task {
            try await wallet.run { _ in
                started.finish()
                for await _ in answering {}
            }
        }
        for await _ in calling {}

        wallet.close()
        let closed: Void? = await withDeadline(.seconds(5)) { await wallet.callsEnded() }

        XCTAssertNotNil(closed)
        let isSaved = try store.commitIf(namespace: "signer", owner: Data([1]), writes: [.put(key: Data([1]), value: Data([1]))])
        XCTAssertFalse(isSaved)
        answered.finish()
        _ = await call.result
    }

    // MARK: - resume

    func testResumeGoesOnOnceTheSignerIsFree() async {
        let host = FakeAppHost()
        host.resumeErrors = [WalletError.Storage(failure: .InUse)]

        await approval(host).resume()

        XCTAssertEqual(host.calls, ["prepare", "resume", "resume"])
    }

    func testResumeLeavesAFailureToTheNextTime() async {
        for error in [WalletError.Storage(failure: .Unavailable), WalletError.Closed] {
            let host = FakeAppHost()
            host.resumeErrors = [error]
            let approval = approval(host)

            await approval.resume()
            XCTAssertEqual(host.calls, ["prepare", "resume"])
            await approval.resume()
            XCTAssertEqual(host.calls, ["prepare", "resume", "prepare", "resume"])
        }
    }

    func testResumesAreAnHourApart() async {
        for error in [WalletError.NotSigner, nil] {
            let host = FakeAppHost()
            host.resumeErrors = [error].compactMap { $0 }
            var approval = approval(host)
            let start = Date()

            for (minutes, resumes) in [(0, 1), (59, 1), (60, 2), (61, 2)] {
                approval.now = { start + TimeInterval(minutes * 60) }
                await approval.resume()
                XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, resumes, "after \(minutes) minutes")
            }
        }
    }

    func testAnApprovalLeftOpenIsResumedAtTheNextReturn() async throws {
        let host = FakeAppHost()
        let approval = approval(host)
        await approval.resume()
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 1)

        host.answers = [.success(.pending)]
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .pending)]
        _ = try await approval.approve(shop, link: link())
        await approval.resume()
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 2)

        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]
        await approval.resume()
        await approval.resume()
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 3)

        // Paykit can have kept an approval that failed, and nothing tells yet.
        host.answers = [.failure(WalletError.Storage(failure: .Full))]
        host.resumeErrors = [WalletError.Storage(failure: .Full)]
        _ = try? await approval.approve(shop, link: link())
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 4)
        await approval.resume()
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 5)
        XCTAssertEqual(host.calls.filter { $0 == "approve" }.count, 2)
    }

    /// The sheet says that Bitkit finishes it by itself, and nobody has to leave the app for that.
    func testAPendingApprovalIsResumedEachMinuteWhileTheAppStaysOpen() async throws {
        let host = FakeAppHost()
        var approval = approval(host)
        let start = Date()
        func resumes(after seconds: TimeInterval) async -> Int {
            approval.now = { start + seconds }
            await approval.resume(onlyPending: true)
            return host.calls.filter { $0 == "resume" }.count
        }
        var count = await resumes(after: 0)
        XCTAssertEqual(count, 0, "nothing is pending")

        host.answers = [.success(.pending)]
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .pending)]
        _ = try await approval.approve(shop, link: link())
        count = await resumes(after: 1)
        XCTAssertEqual(count, 1)
        count = await resumes(after: 60)
        XCTAssertEqual(count, 1, "a minute isn't over")
        host.resumeErrors = [WalletError.Storage(failure: .Unavailable)]
        count = await resumes(after: 61)
        XCTAssertEqual(count, 2)
        count = await resumes(after: 62)
        XCTAssertEqual(count, 2, "a failure waits as well")

        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]
        count = await resumes(after: 121)
        XCTAssertEqual(count, 3)
        count = await resumes(after: 3600)
        XCTAssertEqual(count, 3, "it has ended")
    }

    // MARK: - a newer document of the identity

    private func identityUpdated(_ host: FakeAppHost) {
        host.identityUpdates.note(in: [WalletEvent(id: Data([1]), owners: [], data: .account(event: .identityUpdated(version: 2)))])
    }

    private func resumes(_ host: FakeAppHost) -> Int {
        host.calls.filter { $0 == "resume" }.count
    }

    /// Who signs only a new load of the list shows, so it is told each time.
    func testAnOpenListHearsOfTheEndOfEachResumeHoweverItEnded() async {
        let host = FakeAppHost()
        var approval = approval(host)
        let start = Date()
        approval.now = { start }
        let changes = countAppListChanges()
        host.onResume = { XCTAssertEqual(changes(), self.resumes(host) - 1, "It hasn't ended yet") }
        await approval.resume()
        XCTAssertEqual(changes(), 1)

        let ends: [(String, () -> Void)] = [
            ("another app signs", { host.periodicWorkErrors = [.NotSigner] }),
            ("it still does", { host.resumeErrors = [WalletError.NotSigner] }),
            ("and again", { host.resumeErrors = [WalletError.NotSigner] }),
            ("without an answer", { host.resumeErrors = [WalletError.Storage(failure: .Unavailable)] }),
            ("Bitkit signs again", {}),
        ]
        for (index, (name, prepare)) in ends.enumerated() {
            prepare()
            identityUpdated(host)
            approval.now = { start + TimeInterval((index + 1) * 60) }
            await approval.resume(onlyPending: true)
            XCTAssertEqual(resumes(host), index + 2, name)
            XCTAssertEqual(changes(), index + 2, name)
        }

        approval.now = { start + 3000 }
        await approval.resume(onlyPending: true)
        await approval.resume()
        XCTAssertEqual(resumes(host), 6)
        XCTAssertEqual(changes(), 6, "Nothing was due")
    }

    func testANewerDocumentIsLookedAtOnceAndMoreOfThemOnceAMinute() async {
        let host = FakeAppHost()
        var approval = approval(host)
        let start = Date()
        approval.now = { start }
        await approval.resume()

        for (seconds, isUpdated, count) in [
            (300.0, true, 2), (310, true, 2), (340, true, 2), (359, false, 2), (360, false, 3), (420, false, 3), (3000, false, 3),
        ] {
            if isUpdated {
                identityUpdated(host)
            }
            approval.now = { start + seconds }
            await approval.resume(onlyPending: true)
            XCTAssertEqual(resumes(host), count, "after \(seconds) seconds")
        }
    }

    /// As when an app's certificate is due: what the signer publishes then isn't due again.
    func testAChangeTheLookMakesItselfIsLookedAtOnceMoreAndThatEndsIt() async {
        let host = FakeAppHost()
        var approval = approval(host)
        let start = Date()
        approval.now = { start }
        await approval.resume()
        host.onResume = {
            if self.resumes(host) == 2 {
                self.identityUpdated(host)
            }
        }
        let changes = countAppListChanges()

        identityUpdated(host)
        // The feed asks after each of its reads.
        for minute in 1 ... 180 {
            approval.now = { start + TimeInterval(minute * 60) }
            await approval.resume(onlyPending: true)
        }

        XCTAssertEqual(resumes(host), 3)
        XCTAssertEqual(changes(), 2)
    }

    func testANewerDocumentThatCantBeLookedAtStaysDue() async {
        let hindrances: [(String, (FakeAppHost, inout PaykitAppApproval) -> Void)] = [
            ("in the background", { host, _ in host.isOpen = false }),
            ("while Ring's approval is missing", { _, approval in approval.isOwnKeyHeldBack = { true } }),
        ]
        for (name, hinder) in hindrances {
            let host = FakeAppHost()
            var approval = approval(host)
            let start = Date()
            approval.now = { start }
            await approval.resume()

            var hindered = approval
            hinder(host, &hindered)
            identityUpdated(host)
            hindered.now = { start + 600 }
            await hindered.resume(onlyPending: true)
            await hindered.resume()
            XCTAssertEqual(resumes(host), 1, name)

            // The next return to the app, within the hour.
            host.isOpen = true
            approval.now = { start + 601 }
            await approval.resume()
            XCTAssertEqual(resumes(host), 2, name)
        }
    }

    /// The next read of the feed after it takes the news.
    func testANewerDocumentWaitsForADeletionOfTheProfileATakeoverAndAStartOfTheAccount() async {
        let accountLoss = PaykitAccountLoss()
        accountLoss.signerFound(isStopped: true, at: accountLoss.version)
        XCTAssertNotNil(accountLoss.begin())
        let hindrances: [(String, (inout PaykitAppApproval) -> Void)] = [
            ("a deletion of the profile", { $0.isDeletingProfile = { true } }),
            ("the user's takeover", { $0.isTakingOver = { true } }),
            ("a start of the account", { $0.accountLoss = accountLoss }),
        ]
        for (name, hinder) in hindrances {
            let host = FakeAppHost()
            var approval = approval(host)
            let start = Date()
            approval.now = { start }
            await approval.resume()

            var hindered = approval
            hinder(&hindered)
            identityUpdated(host)
            for seconds in [600.0, 660] {
                hindered.now = { start + seconds }
                await hindered.resume(onlyPending: true)
            }
            XCTAssertEqual(resumes(host), 1, name)

            approval.now = { start + 661 }
            await approval.resume(onlyPending: true)
            XCTAssertEqual(resumes(host), 2, name)
        }
    }

    /// One that came within the minute after a resume isn't taken before that is over, so it still waits then.
    func testANewerDocumentHeardWithinTheMinuteWaitsForADeletionThatBeginsBeforeItIsOver() async {
        let host = FakeAppHost()
        var approval = approval(host)
        let start = Date()
        approval.now = { start }
        await approval.resume()

        identityUpdated(host)
        for (seconds, isDeleting, count) in [(20.0, false, 1), (60, true, 1), (61, false, 2), (121, false, 2)] {
            approval.isDeletingProfile = { isDeleting }
            approval.now = { start + seconds }
            await approval.resume(onlyPending: true)
            XCTAssertEqual(resumes(host), count, "after \(seconds) seconds")
        }
    }

    /// Whatever a resume began for, it looks at the document as well.
    func testAResumeThatIsDueAnywayTakesTheNewerDocument() async {
        let host = FakeAppHost()
        host.resumeErrors = [WalletError.Storage(failure: .Unavailable)]
        var approval = approval(host)
        let start = Date()
        approval.now = { start }
        await approval.resume()

        identityUpdated(host)
        for (seconds, count) in [(60.0, 2), (120, 2)] {
            approval.now = { start + seconds }
            await approval.resume(onlyPending: true)
            XCTAssertEqual(resumes(host), count, "after \(seconds) seconds")
        }
    }

    /// The first resume finds one that was cut short before the app started again, and there may be no other for an hour.
    func testAnApprovalThatWasCutShortGoesOnDuringADeletionOfTheProfileAndAfterOneThatFailed() async {
        let host = FakeAppHost()
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .pending)]
        var approval = approval(host)
        let start = Date()

        approval.isDeletingProfile = { true }
        approval.now = { start }
        await approval.resume()
        XCTAssertEqual(resumes(host), 1)
        approval.now = { start + 60 }
        await approval.resume(onlyPending: true)
        XCTAssertEqual(resumes(host), 2)

        approval.isDeletingProfile = { false }
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]
        approval.now = { start + 120 }
        let ended = await approval.resume(onlyPending: true)
        XCTAssertEqual(resumes(host), 3)
        XCTAssertEqual(ended.map(\.outcome), [.completed])
    }

    /// As one that is read while the wallet closes, or while it opens again.
    func testANewerDocumentIsLookedAtByTheWalletThatOpensAgain() async {
        let host = FakeAppHost()
        var approval = approval(host)
        let start = Date()
        approval.now = { start }
        await approval.resume()
        let before = host.wallet
        before?.close()
        identityUpdated(host)

        let same = PaykitSigningWallet(host: host, publicKey: FakeAppHost.publicKey, sign: host.sign, revokeStore: {}, continuing: before)
        approval.wallet = { same }
        approval.now = { start + 1 }
        await approval.resume()

        XCTAssertEqual(resumes(host), 2)
    }

    func testNoOtherEventMakesTheSignersWorkDue() async {
        let host = FakeAppHost()
        var approval = approval(host)
        let start = Date()
        approval.now = { start }
        await approval.resume()

        host.identityUpdates.note(in: [WalletEvent(id: Data([1]), owners: [], data: .account(event: .renewalSeen))])
        approval.now = { start + 600 }
        await approval.resume(onlyPending: true)

        XCTAssertEqual(resumes(host), 1)
    }

    /// The next wallet can be another pubky's.
    func testEachOpenWalletKeepsItsOwnTimesAndOutcomes() async throws {
        let host = FakeAppHost()
        host.answers = [.success(.pending)]
        _ = try await approval(host).approve(shop, link: link())
        await approval(host).resume()
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 1)

        host.signOut()

        await approval(host).resume(onlyPending: true)
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 1, "nothing is pending there")
        await approval(host).resume()
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 2, "its first one doesn't wait")
    }

    /// The app's return to the front and the wallet's opening can both resume, and Paykit names a finished approval no more.
    func testTwoResumesAtOnceTellHowAnApprovalEndedOnce() async throws {
        let host = FakeAppHost()
        host.answers = [.success(.pending)]
        var approval = approval(host)
        _ = try await approval.approve(shop, link: link())
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]
        let second = OSAllocatedUnfairLock(initialState: Task<[ResumedAppApproval], Never>?.none)
        approval.onResumed = { [approval] _, _ in
            host.resumed = []
            second.withLock { $0 = Task { await approval.resume() } }
            try await Task.sleep(for: .milliseconds(100))
        }

        let ended = await approval.resume()

        XCTAssertEqual(ended.map(\.outcome), [.completed])
        let late = await second.withLock { $0 }?.value
        XCTAssertEqual(late?.map(\.outcome), [])
    }

    /// Paykit goes on with the earlier one for its hour, whatever comes of the new link.
    func testAFailedNewTryKeepsTheEarlierPendingApproval() async throws {
        for error in [WalletError.ApprovalRefused, .Closed, .InvalidInput(field: "app id")] {
            let host = FakeAppHost()
            let approval = approval(host)
            host.answers = [.success(.pending), .failure(error)]
            _ = try await approval.approve(shop, link: link())
            _ = try? await approval.approve(shop, link: otherLink)
            XCTAssertEqual(host.calls.filter { $0 == "approve" }.count, 2)
            host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]

            let ended = await approval.resume(onlyPending: true)

            XCTAssertEqual(ended.map(\.outcome), [.completed])
        }
    }

    /// The user's last word can end while an earlier approval still goes on.
    func testAnEarlierPendingApprovalIsResumedAfterOneThatEnded() async throws {
        let host = FakeAppHost()
        let approval = approval(host)
        host.answers = [.success(.pending), .success(.unconfirmed)]
        _ = try await approval.approve(shop, link: link())
        _ = try await approval.approve(shop, link: otherLink)
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]

        let ended = await approval.resume(onlyPending: true)

        XCTAssertEqual(ended.map(\.outcome), [.completed])
    }

    /// It has its own hour, so it is asked for as often as if it were the newest.
    func testAnEarlierPendingApprovalIsResumedEachMinuteUntilItEnds() async throws {
        for newest in [AppApprovalOutcome.completed, .dropped, .unconfirmed] {
            let host = FakeAppHost()
            var approval = approval(host)
            host.answers = [.success(.pending), .success(newest)]
            _ = try await approval.approve(shop, link: link())
            _ = try await approval.approve(shop, link: otherLink)
            let start = Date()
            for (minute, isPending) in [true, true, false, false].enumerated() {
                approval.now = { start + TimeInterval(minute * 60) }
                let named = [isPending ? .pending : .completed] + (newest == .unconfirmed ? [newest] : [])
                host.resumed = named.map { ResumedAppApproval(appId: shop.appId, outcome: $0) }

                let ended = await approval.resume(onlyPending: true)

                XCTAssertEqual(ended.map(\.outcome), [], "The user's last word stands")
            }
            XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 3, "\(newest)")
        }
    }

    /// Paykit names each open approval of an app, the newest last, and an unconfirmed one again for an hour.
    func testOnlyTheNewestApprovalOfAnAppCounts() async throws {
        for end in [AppApprovalOutcome.completed, .dropped] {
            let host = FakeAppHost()
            var approval = approval(host)
            host.answers = [.success(.pending)]
            _ = try await approval.approve(shop, link: link())
            let start = Date()
            let resumes: [([AppApprovalOutcome], ended: [AppApprovalOutcome])] = [
                ([.unconfirmed, .pending], []), ([.unconfirmed, end], [end]), ([.unconfirmed], []), ([.completed], []),
            ]
            for (index, (named, ended)) in resumes.enumerated() {
                approval.now = { start + TimeInterval(index * 60 * 60) }
                host.resumed = named.map { ResumedAppApproval(appId: shop.appId, outcome: $0) }

                let answered = await approval.resume()

                XCTAssertEqual(answered.map(\.outcome), ended, "\(named)")
            }
            XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, resumes.count)
        }
    }

    /// The shop has joined through it.
    func testAnOpenListHearsOfAnEarlierApprovalThatCompletes() async throws {
        let host = FakeAppHost()
        let approval = approval(host)
        host.answers = [.success(.pending)]
        _ = try await approval.approve(shop, link: link())
        host.resumed = [.completed, .pending].map { ResumedAppApproval(appId: shop.appId, outcome: $0) }
        let changes = countAppListChanges()

        let ended = await approval.resume()

        XCTAssertEqual(ended.map(\.outcome), [])
        XCTAssertEqual(changes(), 2, "Of the app, and of the resume's end")
        XCTAssertEqual(host.calls.last, "finish")
    }

    /// Paykit names only the app, so a new approval that failed can't take the end of an earlier one for its own.
    func testAFailedNewTryDoesntEndAsTheEarlierApprovalDid() async throws {
        let host = FakeAppHost()
        let approval = approval(host)
        host.answers = [.success(.pending), .failure(WalletError.Storage(failure: .Full))]
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]
        _ = try await approval.approve(shop, link: link())
        var ended: [AppApprovalOutcome] = []
        let subscription = PaykitAppApproval.ended.sink { ended.append($0.outcome) }
        defer { subscription.cancel() }

        do {
            let outcome = try await approval.approve(shop, link: otherLink)
            XCTFail("The new approval didn't end with \(outcome)")
        } catch WalletError.Storage(failure: .Full) {}

        XCTAssertEqual(ended, [.completed])
    }

    func testAFailedNewTryThatPaykitKeptStandsAsItIsNamedLast() async throws {
        for (retried, named) in [(otherLink, [AppApprovalOutcome.completed, .pending]), (link(), [.pending])] {
            let host = FakeAppHost()
            let approval = approval(host)
            await approval.resume()
            host.answers = [.success(.pending), .failure(WalletError.Storage(failure: .Full))]
            host.resumed = named.map { ResumedAppApproval(appId: shop.appId, outcome: $0) }
            _ = try await approval.approve(shop, link: link())

            let outcome = try await approval.approve(shop, link: retried)

            XCTAssertEqual(outcome, .pending)
        }
    }

    /// Paykit names every approval of the shop whose hour isn't over, whatever became of the newest.
    func testAFailedNewTryIsNotTakenForOneOfSeveralEarlierApprovals() async throws {
        let thirdLink = link("&n=3")
        // The earlier approvals' outcomes, those named after the failure, and how the new one then stands.
        let cases: [([AppApprovalOutcome], [AppApprovalOutcome], AppApprovalOutcome?)] = [
            ([.pending, .completed], [.completed], nil),
            ([.pending, .completed], [.completed, .pending], .pending),
            ([.unconfirmed, .dropped], [.unconfirmed], nil),
            ([.unconfirmed, .unconfirmed], [.unconfirmed, .unconfirmed], nil),
            ([.unconfirmed, .unconfirmed], [.unconfirmed, .unconfirmed, .completed], .completed),
        ]
        for (earlier, named, expected) in cases {
            let host = FakeAppHost()
            let approval = approval(host)
            await approval.resume()
            host.answers = earlier.map { .success($0) } + [.failure(WalletError.Storage(failure: .Full))]
            for (link, _) in zip([link(), otherLink], earlier) {
                _ = try await approval.approve(shop, link: link)
            }
            host.resumed = named.map { ResumedAppApproval(appId: shop.appId, outcome: $0) }

            let outcome = try? await approval.approve(shop, link: thirdLink)

            XCTAssertEqual(outcome, expected, "\(earlier) \(named)")
        }
    }

    /// Those from before a restart aren't known until the first resume.
    func testAFailedNewTryEndsAsNoneTheWalletOpenedWith() async {
        for hasResumed in [false, true] {
            let host = FakeAppHost()
            let approval = approval(host)
            host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .pending)]
            if hasResumed {
                await approval.resume()
            }
            host.answers = [.failure(WalletError.Storage(failure: .Full))]
            host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]

            let outcome = try? await approval.approve(shop, link: link())

            XCTAssertNil(outcome)
        }
    }

    /// A shop approved before is told of again once its new approval ends.
    func testAnApprovalPaykitMayHaveKeptIsToldOfWhenItEnds() async throws {
        let host = FakeAppHost()
        let approval = approval(host)
        host.answers = [.success(.completed), .failure(WalletError.Storage(failure: .Full))]
        _ = try await approval.approve(shop, link: link())
        host.resumeErrors = [WalletError.Storage(failure: .Unavailable)]
        _ = try? await approval.approve(shop, link: link())
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]

        let ended = await approval.resume(onlyPending: true)

        XCTAssertEqual(ended.map(\.outcome), [.completed])
    }

    func testAResumeThatFailedIsRepeatedWhileTheAppStaysOpen() async {
        let host = FakeAppHost()
        host.resumeErrors = [WalletError.Storage(failure: .Unavailable)]
        var approval = approval(host)
        await approval.resume()

        approval.now = { Date() + 60 }
        await approval.resume(onlyPending: true)
        await approval.resume(onlyPending: true)

        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 2)
    }

    /// The feed asks after each of its reads.
    func testTheKeyIsReadOnlyForAResumeThatIsDue() async {
        let host = FakeAppHost()
        var approval = approval(host)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        approval.secretKeyHex = { [secretKeyHex] in
            reads.withLock { $0 += 1 }
            return secretKeyHex
        }

        await approval.resume(onlyPending: true)

        XCTAssertEqual(reads.withLock { $0 }, 0)
    }

    /// A resume that fails after it ended an approval doesn't say so, and the next one no longer names it.
    func testAPendingApprovalPaykitNoLongerNamesIsUnconfirmed() async throws {
        let host = FakeAppHost()
        host.answers = [.success(.pending)]
        _ = try await approval(host).approve(shop, link: link())

        let ended = await approval(host).resume()

        XCTAssertEqual(ended.map(\.appId), [shop.appId])
        XCTAssertEqual(ended.map(\.outcome), [.unconfirmed])
        await approval(host).resume(onlyPending: true)
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 1, "nothing is pending anymore")
    }

    /// Paykit names an unconfirmed approval again at every resume, for an hour.
    func testResumeAnswersAnOutcomeOnce() async throws {
        let host = FakeAppHost()
        var approval = approval(host)
        host.answers = [.success(.pending)]
        _ = try await approval.approve(shop, link: link())
        host.resumed = [
            ResumedAppApproval(appId: shop.appId, outcome: .unconfirmed),
            ResumedAppApproval(appId: Data(repeating: 8, count: 16), outcome: .dropped),
        ]

        let first = await approval.resume()
        approval.now = { Date() + 60 * 60 }
        let second = await approval.resume()

        XCTAssertEqual(first.map(\.outcome), [.unconfirmed, .dropped])
        XCTAssertEqual(second.map(\.outcome), [])
        XCTAssertEqual(host.calls.filter { $0 == "resume" }.count, 2)
    }

    func testResumeDoesNotOpenThePaykitWallet() async {
        let host = FakeAppHost()

        await approval(host, isOpen: false).resume()

        XCTAssertEqual(host.calls, [])
    }

    func testResumeTellsOnlyOfTheShopsThatAreNowApproved() async {
        let host = FakeAppHost()
        host.resumed = [AppApprovalOutcome.completed, .pending, .unconfirmed, .dropped].enumerated().map {
            ResumedAppApproval(appId: Data(repeating: UInt8($0.offset), count: 16), outcome: $0.element)
        }

        await approval(host).resume()

        XCTAssertEqual(host.calls, ["prepare", "resume", "finish"])
    }

    func testAnAccountWhoseSetupCantBeSavedDoesntHideHowTheApprovalEnded() async {
        let host = FakeAppHost()
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]
        var approval = approval(host)
        approval.onResumed = { _, _ in throw WatchOnlyAccountError.authorizationAccountMissing }

        let resumed = await approval.resume()

        XCTAssertEqual(resumed.map(\.outcome), [.completed])
    }

    // MARK: - Starting the account again

    func testAnAccountStartsAgainOnceTheSignerIsFree() async throws {
        let host = FakeAppHost()
        host.isStartBusyOnce = true
        let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 3, reason: .dataContradicts)

        try await approval(host).startAccountAgain(loss)

        XCTAssertEqual(host.calls, ["startAgain", "startAgain"])
        XCTAssertEqual(host.startedLosses, [loss, loss])
    }

    private static let stopped = WalletError.Recovery(failure: PaykitFakeFailure(code: "stopped"))

    /// The wallet still reads and pays then, so nothing of it stops and nobody is asked.
    func testASignerThatStoppedIsOfferedAStartUntilItGoesOn() async throws {
        let stopped = Self.stopped
        let calls: [(name: String, call: (FakeAppHost, PaykitAppApproval) async throws -> Void)] = [
            ("review", { host, approval in
                host.reviewErrors = [stopped]
                _ = try await approval.approve(self.shop, link: self.link())
            }),
            ("resume", { host, approval in
                host.periodicWorkErrors = [stopped]
                await approval.resume()
            }),
        ]
        for (name, call) in calls {
            for (next, goesOn) in [(nil, true), (.NotSigner, true), (.RuntimeUnavailable, false), (stopped, false)] as [(WalletError?, Bool)] {
                let host = FakeAppHost()
                var approval = approval(host)
                let accountLoss = PaykitAccountLoss()
                approval.accountLoss = accountLoss

                try? await call(host, approval)
                XCTAssertEqual(accountLoss.offered, .lost(nil), name)
                XCTAssertEqual(accountLoss.state, .none, name)
                XCTAssertFalse(accountLoss.asksUser, name)

                // The list of apps is answered also while the signer is stopped.
                let signer = try await approval.open()
                _ = try await approval.callSigner(signer) { try await $0.apps(identitySecret: $1) }
                XCTAssertEqual(accountLoss.offered, .lost(nil), name)

                host.periodicWorkErrors = [next].compactMap { $0 }
                await approval.resume()
                XCTAssertEqual(accountLoss.offered, goesOn ? .none : .lost(nil), "\(name), then \(String(describing: next))")
            }
        }
    }

    private static let startUnfinished = WalletError.Recovery(failure: PaykitFakeFailure(code: "account_start_unfinished"))

    /// The calls for the identity's other apps, and what lets the next one fail.
    private var signerCalls: [(name: String, fail: (FakeAppHost, WalletError) -> Void, call: (PaykitAppApproval) async throws -> Void)] {
        let link = link()
        func call(_ call: @escaping PaykitAppApproval.SignerCall<Void>) -> (PaykitAppApproval) async throws -> Void {
            { try await $0.callSigner($0.open(), call) }
        }
        return [
            ("review", { $0.reviewErrors.append($1) }, { _ = try await $0.review(link: link, signer: $0.open()) }),
            ("apps", { $0.appsErrors.append($1) }, call { host, secret in _ = try await host.apps(identitySecret: secret) }),
            ("resume", { $0.resumeErrors.append($1) }, { await $0.resume() }),
            ("revoke", { host, error in
                host.apps = [AppSummaryView(
                    appId: Data([1]), standing: .listed, scopes: [], expiresAtMs: nil, appRecordPath: "/pub/a"
                )]
                host.revokeErrors.append(error)
            }, call { host, secret in _ = try await host.revokeApp(identitySecret: secret, appId: Data([1])) }),
        ]
    }

    /// The signer does nothing else before, and the user confirmed that start already.
    func testACallThatFindsAnAccountStartCutShortIsMadeAgainOnceThatIsFinished() async throws {
        for (name, fail, call) in signerCalls {
            let host = FakeAppHost()
            var approval = approval(host)
            let accountLoss = PaykitAccountLoss()
            approval.accountLoss = accountLoss
            fail(host, Self.startUnfinished)

            try await call(approval)

            XCTAssertEqual(host.startedLosses, [nil], name)
            XCTAssertEqual(host.finishes, [true], name)
            XCTAssertEqual(host.identitySecrets.count, name == "review" ? 1 : 2, "\(name) is made once more")
            XCTAssertEqual(accountLoss.offered, .none, name)
        }
    }

    /// The start is left to the user then, and nothing begins another one.
    func testAnAccountStartThatCannotBeFinishedFailsTheCallAndIsOffered() async throws {
        for (name, fail, call) in signerCalls where name != "resume" {
            for refusal in [WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_unavailable")), Self.stopped] {
                let host = FakeAppHost()
                var approval = approval(host)
                let accountLoss = PaykitAccountLoss()
                approval.accountLoss = accountLoss
                fail(host, Self.startUnfinished)
                host.startErrors = [refusal]

                do {
                    try await call(approval)
                    XCTFail("\(name) can't be made")
                } catch let error as WalletError {
                    XCTAssertEqual(PaykitWalletService.describe(error), PaykitWalletService.describe(refusal), name)
                }

                XCTAssertEqual(host.startedLosses, [nil], name)
                XCTAssertEqual(accountLoss.offered, .lost(nil), name)
                XCTAssertFalse(accountLoss.asksUser, "The wallet still reads and pays")
                await approval.resume()
                XCTAssertEqual(accountLoss.offered, .none, "\(name): the signer goes on")
            }
        }
    }

    /// Finishing the start can take longer than the hour that a yes counts for.
    func testAnApprovalThatFindsAnAccountStartCutShortIsAskedForAgain() async throws {
        let host = FakeAppHost()
        var approval = approval(host)
        approval.accountLoss = PaykitAccountLoss()
        host.answers = [.failure(Self.startUnfinished), .success(.completed)]

        do {
            _ = try await approval.approve(shop, link: link())
            XCTFail("The user's yes was for the other review")
        } catch is CancellationError {}
        XCTAssertEqual(host.finishes, [true])
        XCTAssertEqual(host.approvedReviews, [1])

        let outcome = try await approval.approve(shop, link: link())
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(host.approvedReviews, [1, 2])
        XCTAssertEqual(host.finishes, [true])
    }

    /// Those have other causes too.
    func testNoOtherRefusalOffersAStart() async {
        let refusals: [(name: String, refuse: (FakeAppHost) -> Void)] = [
            ("review", { $0.reviewErrors = [WalletError.ApprovalRefused] }),
            ("approval", { $0.answers = [.failure(WalletError.ApprovalRefused)] }),
            ("resume", { $0.resumeErrors = [WalletError.ApprovalRefused] }),
            ("periodic work", { $0.periodicWorkErrors = [.ApprovalRefused] }),
        ]
        for (name, refuse) in refusals {
            let host = FakeAppHost()
            var approval = approval(host)
            let accountLoss = PaykitAccountLoss()
            approval.accountLoss = accountLoss
            refuse(host)

            _ = try? await approval.approve(shop, link: link())
            XCTAssertEqual(accountLoss.offered, .none, name)
            await approval.resume()
            XCTAssertEqual(accountLoss.offered, .none, name)
        }
    }

    /// Whichever call finds it.
    func testASignerThatSignsElsewhereByNowIsOfferedNoStart() async throws {
        let host = FakeAppHost()
        var approval = approval(host)
        let accountLoss = PaykitAccountLoss()
        approval.accountLoss = accountLoss
        accountLoss.signerFound(isStopped: true, at: accountLoss.version)

        let signer = try await approval.open()
        _ = try? await approval.callSigner(signer) { _, _ in throw WalletError.NotSigner }

        XCTAssertEqual(accountLoss.offered, .none)
    }

    func testWhereRingSignsNoAccountStartsAgain() async throws {
        let wallet = PaykitSigningWallet(
            host: FakeAppHost(), publicKey: FakeAppHost.publicKey, sign: { _, _ in throw WalletError.Closed }, revokeStore: {}
        )
        do {
            try await wallet.startAccountAgain(identitySecret: Data([9]), nil)
            XCTFail("expected a refusal")
        } catch WalletError.NotSigner {}
    }

    // MARK: - Damaged signer records

    func testAReviewGoesOnAfterItsSignerWasRepaired() async throws {
        let host = FakeAppHost()
        host.reviewErrors = [WalletError.SignerRestoreRequired]
        host.isRestoreBusyOnce = true

        let outcome = try await approval(host).approve(shop, link: link())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(host.calls, ["review", "restoreSigner", "restoreSigner", "review", "prepare", "approve"])
    }

    func testAnApprovalGoesOnWithANewReviewAfterItsSignerWasRepaired() async throws {
        let host = FakeAppHost()
        host.answers = [.failure(WalletError.SignerRestoreRequired), .success(.completed)]

        let outcome = try await approval(host).approve(shop, link: link())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(host.calls, ["review", "prepare", "approve", "restoreSigner", "review", "approve"])
        XCTAssertEqual(host.approvedReviews, [1, 2])
        XCTAssertEqual(Set(host.links).count, 1)
    }

    func testASignerThatStaysDamagedIsRepairedOnceForACall() async {
        let host = FakeAppHost()
        host.reviewErrors = [WalletError.SignerRestoreRequired, WalletError.SignerRestoreRequired]

        do {
            _ = try await approval(host).approve(shop, link: link())
            XCTFail("Expected the failure")
        } catch {
            guard case WalletError.SignerRestoreRequired = error else { return XCTFail("Unexpected error \(error)") }
        }
        XCTAssertEqual(host.calls, ["review", "restoreSigner", "review"])
    }

    func testSignerWorkThatFoundDamagedRecordsIsDoneAgainOnceTheyAreRepaired() async {
        let host = FakeAppHost()
        host.periodicWorkErrors = [.SignerRestoreRequired]
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .pending)]

        let resumed = await approval(host).resume()

        XCTAssertEqual(host.calls, ["prepare", "resume", "restoreSigner", "resume"])
        XCTAssertEqual(resumed.map(\.outcome), [.pending], "Named by both answers, counted once")
        XCTAssertEqual(host.keptSignerIds, [Data([9]), Data([9])], "The ID of each answer")
    }

    func testTheSignerIdOfAResumeThatCannotTellWhetherThisPhoneStillSignsIsNotKept() async {
        // The backup may hold the ID of another phone's signer already, which a restore needs.
        for error in [WalletError.NotSigner, .RuntimeUnavailable] {
            let host = FakeAppHost()
            host.periodicWorkErrors = [error]

            _ = await approval(host).resume()

            XCTAssertEqual(host.calls, ["prepare", "resume"], "\(error)")
            XCTAssertTrue(host.keptSignerIds.isEmpty, "\(error)")
        }
    }

    func testEveryAnswerThatTellsWhoSignsIsNoted() async {
        let host = FakeAppHost()
        host.periodicWorkErrors = [.RuntimeUnavailable]
        _ = await approval(host).resume()
        XCTAssertNil(host.isSignedElsewhere, "It can't tell")

        host.periodicWorkErrors = [.NotSigner]
        _ = await approval(host).resume()
        XCTAssertEqual(host.isSignedElsewhere, true)

        host.periodicWorkErrors = [.RuntimeUnavailable]
        _ = await approval(host).resume()
        XCTAssertEqual(host.isSignedElsewhere, true)

        host.periodicWorkErrors = [.SignerRestoreRequired]
        _ = await approval(host).resume()
        XCTAssertEqual(host.isSignedElsewhere, false, "Signs here again after the repair")

        let other = FakeAppHost()
        other.resumeErrors = [WalletError.NotSigner]
        _ = await approval(other).resume()
        XCTAssertEqual(other.isSignedElsewhere, true)
    }

    func testARepairThatDidNotHappenDoesNotNoteAnotherSigner() async {
        let host = FakeAppHost()
        host.saysElsewhere = { _ in false }
        host.periodicWorkErrors = [.SignerRestoreRequired, .SignerRestoreRequired]
        _ = await approval(host).resume()
        XCTAssertNil(host.isSignedElsewhere)

        host.reviewErrors = [WalletError.SignerRestoreRequired, WalletError.SignerRestoreRequired]
        _ = try? await approval(host).approve(shop, link: link())
        XCTAssertNil(host.isSignedElsewhere)
    }

    func testAnApprovalResumedBeforeTheRepairFailedStillCounts() async {
        let host = FakeAppHost()
        host.periodicWorkErrors = [.SignerRestoreRequired]
        host.signerRestore = .failure(PaykitSignerRestoreUsed())
        host.resumed = [ResumedAppApproval(appId: shop.appId, outcome: .completed)]

        let resumed = await approval(host).resume()

        XCTAssertEqual(resumed.map(\.outcome), [.completed])
        XCTAssertEqual(host.calls, ["prepare", "resume", "restoreSigner", "finish"])
    }

    func testAWalletANewerBitkitSignedForSaysSo() async {
        let host = FakeAppHost()
        host.openFailure = WalletError.UpdateRequired

        do {
            _ = try await approval(host, opensWith: false, isOpen: false).approve(shop, link: link())
            XCTFail("Expected the failure")
        } catch {
            XCTAssertEqual(pubkyAuthApprovalFailureDescription(error), t("profile__update_required"))
            XCTAssertEqual(AuthorizedAppsView.Content(error), .updateRequired)
            XCTAssertEqual(AppViewModel.toastDescription(for: error), t("profile__update_required"))
        }
    }

    // MARK: - A pubky linked from Pubky Ring

    /// Reads the key as the wallet does: the one Ring shares, never that of an identity Bitkit held before.
    private func ringApproval(_ host: FakeAppHost, isOpen: Bool = true, sharedKey: @escaping @Sendable () -> String?) -> PaykitAppApproval {
        var approval = approval(host, opensWith: false, isOpen: isOpen)
        approval.secretKeyHex = {
            PaykitWalletService.heldSecretKeyHex(
                adopted: (SharedPubkyKeychain.ringSourceApp, "pubky"), storedKey: { String(repeating: "22", count: 32) },
                sharedKey: { _, _ in sharedKey() }
            )
        }
        return approval
    }

    func testAPubkyFromRingIsApprovedAndResumedWithTheKeyRingShares() async throws {
        let host = FakeAppHost()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let approval = ringApproval(host) { [secretKeyHex] in
            reads.withLock { $0 += 1 }
            return secretKeyHex
        }

        let outcome = try await approval.approve(shop, link: link())
        await approval.resume()

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(host.calls, ["review", "prepare", "approve", "prepare", "resume"])
        XCTAssertEqual(host.identitySecrets, Array(repeating: secretKeyHex.hexaData, count: 3))
        XCTAssertEqual(reads.withLock { $0 }, 2, "Read again for each use")
    }

    func testAPubkyRingManagesIsNotApprovedHere() async {
        let openWallet = FakeAppHost()
        openWallet.reviewErrors = [WalletError.NotSigner]
        openWallet.resumeErrors = [WalletError.NotSigner]
        await assertRefusedAsOtherSigner(openWallet, isOpen: true)
        let resumed = await ringApproval(openWallet) { [secretKeyHex] in secretKeyHex }.resume()
        XCTAssertTrue(resumed.isEmpty)
        XCTAssertEqual(openWallet.calls, ["review", "prepare", "resume"])

        for failure in [WalletError.NotSigner, .SignerRestoreRequired] {
            let closedWallet = FakeAppHost()
            closedWallet.openFailure = failure
            await assertRefusedAsOtherSigner(closedWallet, isOpen: false)
            XCTAssertEqual(closedWallet.calls, ["open"])
        }
    }

    func testAWalletThatStaysClosedAfterItsSignerRestoreIsNotTakenForOneRingManages() async {
        let host = FakeAppHost()
        host.openFailure = PaykitSignerRestoreUsed()
        let approval = ringApproval(host, isOpen: false) { [secretKeyHex] in secretKeyHex }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { try await approval.approve(self.shop, link: self.link()) }

        XCTAssertEqual(host.calls, ["open"])
    }

    private func assertRefusedAsOtherSigner(_ host: FakeAppHost, isOpen: Bool, line: UInt = #line) async {
        do {
            _ = try await ringApproval(host, isOpen: isOpen) { [secretKeyHex] in secretKeyHex }.approve(shop, link: link())
            XCTFail("Expected a refusal", line: line)
        } catch {
            guard case WalletError.NotSigner = error else { return XCTFail("Unexpected error \(error)", line: line) }
        }
    }

    func testNothingIsSentOnceRingSharesTheKeyNoMore() async {
        let host = FakeAppHost()
        let approval = ringApproval(host) { nil }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { try await approval.approve(self.shop, link: self.link()) }
        await approval.resume()

        XCTAssertEqual(host.calls, [])
    }

    // MARK: - Grants

    func testGrantIsMadeForExactlyWhatPaykitAsksFor() async throws {
        let grants = PaykitGrantApprover(secretKeyHex: "secret") { link, capabilities, clientId, secretKeyHex in
            XCTAssertEqual([link, capabilities, clientId, secretKeyHex], ["link", "/pub/a/:rw", "shop.test", "secret"])
        }

        try await grants.approveGrant(link: "link", clientId: "shop.test", capabilities: "/pub/a/:rw")
    }

    func testOnlyAFailureBeforeSendingLetsPaykitAskForTheGrantAgain() async {
        let beforeSending: [Error] = [
            PubkyError.InvalidInput(reason: ""), PubkyError.Refused(reason: ""), PubkyError.InvalidCapabilities(reason: ""),
            PubkyError.AuthFailed(reason: ""), PubkyError.KeyError(reason: ""),
        ]
        let unknown: [Error] = [
            PubkyError.Transport(reason: ""), PubkyError.Identity(reason: ""), PubkyError.WriteFailed(reason: ""),
            PubkyError.ConcurrentUpdate(reason: ""), CancellationError(), URLError(.timedOut),
        ]
        for (errors, expected) in [(beforeSending, GrantError.NotSent), (unknown, GrantError.Unknown)] {
            for error in errors {
                let grants = PaykitGrantApprover(secretKeyHex: "secret") { _, _, _, _ in throw error }
                do {
                    try await grants.approveGrant(link: "link", clientId: "shop.test", capabilities: "/pub/a/:rw")
                    XCTFail("Expected \(expected) for \(error)")
                } catch let answered {
                    XCTAssertEqual(answered as? GrantError, expected, "\(error)")
                }
            }
        }
    }

    func testAGrantThatTakesTooLongHasAnUnknownOutcomeAndGoesOn() async {
        let release = AsyncStream<Void>.makeStream()
        let finished = expectation(description: "The grant went on to its end")
        let grants = PaykitGrantApprover(secretKeyHex: "secret", timeLimit: .milliseconds(20)) { _, _, _, _ in
            for await _ in release.stream {}
            XCTAssertFalse(Task.isCancelled)
            finished.fulfill()
        }

        do {
            try await grants.approveGrant(link: "link", clientId: "shop.test", capabilities: "/pub/a/:rw")
            XCTFail("Expected no answer")
        } catch {
            XCTAssertEqual(error as? GrantError, .Unknown)
        }
        release.continuation.finish()
        await fulfillment(of: [finished], timeout: 5)
    }

    /// bitkit-core checks the link before it sends anything, so a relay that can't be reached is the first thing that may fail.
    func testCoreTakesALinkWithAnAppRequest() async throws {
        try await PubkyService.configureClient()
        do {
            try await PaykitGrantApprover.approveWithCore(link(relay: "http://127.0.0.1:9/inbox/"), capabilities, "shop.test", secretKeyHex)
            XCTFail("Nothing listens on this relay")
        } catch PubkyError.Transport {
            // The link itself was taken.
        } catch {
            XCTFail("bitkit-core refused the link: \(error)")
        }
    }

    private func assertThrows(
        _ expected: PaykitAppApprovalError,
        _ body: () async throws -> AppApprovalOutcome,
        line: UInt = #line
    ) async {
        do {
            let outcome = try await body()
            XCTFail("Expected \(expected), got \(outcome)", line: line)
        } catch {
            XCTAssertEqual(error as? PaykitAppApprovalError, expected, line: line)
        }
    }
}

private extension PaykitAppApproval {
    /// The steps a shop without a claim goes through, in the wallet's turn.
    func approve(
        _ shop: PaykitShopRequest, link: String, shownPublicKey: String? = FakeAppHost.publicKey
    ) async throws -> AppApprovalOutcome {
        let signer = try await open(link: link, shownPublicKey: shownPublicKey)
        return try await signer.wallet.takeTurn {
            let app = try await review(link: link, signer: signer)
            return try await approve(app, of: shop, link: link, signer: signer)
        }
    }
}

/// Paykit's side of an approval; it records the calls and answers what the test sets.
final class FakeAppHost: PaykitAppApprovalHost, @unchecked Sendable {
    /// Of the key the tests sign with.
    static let publicKey = publicKey(String(repeating: "11", count: 32)) ?? ""

    static func publicKey(_ secretKeyHex: String?) -> String? {
        secretKeyHex.flatMap { try? PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: $0) }
    }

    /// The wallet of the approvals made here, until it signs out or another pubky approves.
    private(set) var wallet: PaykitSigningWallet?
    var isOpen = true
    var opensWith = true
    var openFailure: Error?
    var reviewErrors: [Error] = []
    var grantPaths: [GrantPathView] = []
    var resumeErrors: [Error] = []
    /// Why the signer's own work stopped, one after the other.
    var periodicWorkErrors: [WalletError] = []
    /// What restoring the signer answers.
    var signerRestore: Result<Void, Error> = .success(())
    var isRestoreBusyOnce = false
    var isStartBusyOnce = false
    /// Why the next starts of the account fail.
    var startErrors: [Error] = []
    private(set) var startedLosses: [AccountLoss?] = []
    /// Whether each start only finishes one that was cut short.
    private(set) var finishes: [Bool] = []
    private(set) var keptSignerIds: [Data] = []
    /// Who signs, as noted last.
    private(set) var isSignedElsewhere: Bool?
    let identityUpdates = PaykitIdentityUpdates()
    var saysElsewhere: @Sendable (Error) -> Bool = { PaykitWalletService.isManagedElsewhere($0) }
    var resumed: [ResumedAppApproval] = []
    var apps: [AppSummaryView] = []
    var appsErrors: [Error] = []
    var revokeErrors: [Error] = []
    /// What a revocation leaves an app at, also when the call then fails; nil keeps it as it is.
    var standingAfterRevoke: AppStandingView? = .removed
    private(set) var calls: [String] = []
    private(set) var links: [String] = []
    private(set) var identitySecrets: [Data] = []
    /// What the approvals answer, one after the other.
    var answers: [Result<AppApprovalOutcome, Error>] = [.success(.completed)]
    var onReview: () -> Void = {}
    var onResume: () -> Void = {}
    var onApprove: () async -> Void = {}
    var onRevoke: () -> Void = {}
    var sign: PaykitSigningWallet.Sign = { _, _ in throw WalletError.Closed }
    /// The reviews that were approved, by number.
    private(set) var approvedReviews: [Int] = []
    private var reviews = 0

    func record(_ call: String) {
        calls.append(call)
    }

    /// The next approval opens the wallet anew.
    func signOut() {
        wallet?.close()
        wallet = nil
    }

    func approval(secretKeyHex: String?) -> PaykitAppApproval {
        var approval = PaykitAppApproval()
        approval.identityUpdates = identityUpdates
        approval.secretKeyHex = { secretKeyHex }
        let publicKey = Self.publicKey(secretKeyHex) ?? ""
        let wallet = if let open = self.wallet, open.publicKey == publicKey {
            open
        } else {
            PaykitSigningWallet(
                host: self, publicKey: publicKey,
                signerCare: .init(
                    restore: { identitySecret in
                        XCTAssertEqual(identitySecret, secretKeyHex?.hexaData)
                        self.record("restoreSigner")
                        if self.isRestoreBusyOnce {
                            self.isRestoreBusyOnce = false
                            throw WalletError.Storage(failure: .InUse)
                        }
                        try self.signerRestore.get()
                    },
                    keepId: { self.keptSignerIds.append($0) },
                    startAccountAgain: { identitySecret, loss, isFinishing in
                        XCTAssertEqual(identitySecret, secretKeyHex?.hexaData)
                        self.record("startAgain")
                        self.startedLosses.append(loss)
                        self.finishes.append(isFinishing)
                        if self.isStartBusyOnce {
                            self.isStartBusyOnce = false
                            throw WalletError.Storage(failure: .InUse)
                        }
                        if !self.startErrors.isEmpty {
                            throw self.startErrors.removeFirst()
                        }
                    },
                    noteSigner: { self.isSignedElsewhere = $0 },
                    saysElsewhere: saysElsewhere,
                    takeOverSigning: { _ in self.record("takeOver") }
                ),
                sign: { try await self.sign($0, $1) }, revokeStore: {}
            )
        }
        self.wallet = wallet
        approval.wallet = { self.isOpen ? wallet : nil }
        approval.openWallet = {
            self.record("open")
            self.isOpen = self.opensWith
            return self.openFailure
        }
        approval.prepareGrants = { _ in self.record("prepare") }
        approval.approveReviewed = { app, identitySecret, _ in
            await self.onApprove()
            return try self.approve(app, identitySecret: identitySecret)
        }
        approval.approveGrant = { _, _, _, _ in self.record("grant") }
        approval.onResumed = { _, _ in self.record("finish") }
        return approval
    }

    func reviewApp(identitySecret: Data, link: String) async throws -> ReviewedApp {
        record("review")
        links.append(link)
        onReview()
        if !reviewErrors.isEmpty {
            throw reviewErrors.removeFirst()
        }
        identitySecrets.append(identitySecret)
        reviews += 1
        return FakeReviewedApp(number: reviews, grantPaths: grantPaths)
    }

    /// Paykit approves a review once and refuses it after that. A busy signer leaves it as it is.
    func approve(_ app: ReviewedApp, identitySecret: Data) throws -> AppApprovalOutcome {
        record("approve")
        let number = try XCTUnwrap(app as? FakeReviewedApp).number
        guard !approvedReviews.contains(number) else {
            XCTFail("A review is approved only once")
            throw WalletError.InvalidInput(field: "review")
        }
        let answer = answers.removeFirst()
        if case .failure(WalletError.Storage(failure: .InUse)) = answer {
            return try answer.get()
        }
        approvedReviews.append(number)
        identitySecrets.append(identitySecret)
        return try answer.get()
    }

    func resumeAppApprovals(identitySecret: Data, grants: GrantApprover) async throws -> ResumedAppApprovals {
        record("resume")
        identitySecrets.append(identitySecret)
        onResume()
        if !resumeErrors.isEmpty {
            throw resumeErrors.removeFirst()
        }
        return ResumedAppApprovals(
            signerId: Data([9]), approvals: resumed, periodicWorkError: periodicWorkErrors.isEmpty ? nil : periodicWorkErrors.removeFirst()
        )
    }

    func apps(identitySecret: Data) async throws -> [AppSummaryView] {
        identitySecrets.append(identitySecret)
        if !appsErrors.isEmpty {
            throw appsErrors.removeFirst()
        }
        return apps
    }

    func revokeApp(identitySecret: Data, appId: Data) async throws -> RevokedApp {
        record("revoke")
        identitySecrets.append(identitySecret)
        onRevoke()
        let index = try XCTUnwrap(apps.firstIndex { $0.appId == appId })
        if let standingAfterRevoke {
            apps[index].standing = standingAfterRevoke
        }
        if !revokeErrors.isEmpty {
            throw revokeErrors.removeFirst()
        }
        return RevokedApp(standing: apps[index].standing, appRecordPath: apps[index].appRecordPath)
    }
}

/// A reviewed app with no Rust object behind it; the host above answers for it.
private final class FakeReviewedApp: ReviewedApp, @unchecked Sendable {
    let number: Int
    private let grantPaths: [GrantPathView]

    init(number: Int, grantPaths: [GrantPathView]) {
        self.number = number
        self.grantPaths = grantPaths
        super.init(noPointer: NoPointer())
    }

    override func summary() -> AppReviewView {
        AppReviewView(
            appId: Data(), clientId: "", scopes: [], permissions: [], capabilities: "", grantPaths: grantPaths, dispatchOrigin: "", renews: false
        )
    }

    required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
        fatalError("fakes have no pointer")
    }
}
