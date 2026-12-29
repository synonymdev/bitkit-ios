@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

final class PaykitAuthorizedAppsTests: XCTestCase {
    private let ownAppId = Data(repeating: 1, count: 16)
    private let shopAppId = Data(repeating: 2, count: 16)
    private let otherAppId = Data(repeating: 3, count: 16)
    private let shopScopes: [AppScope] = [.requestLabel(label: "shop"), .settlements, .contacts]
    private let suiteName = "PaykitAuthorizedAppsTests"
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// The paths whose grants ended, and the errors that ending them answers first.
    private final class Grants {
        var ended: [String] = []
        var errors: [Error] = []
        var onEnd: () -> Void = {}
    }

    private func summary(
        _ appId: Data, _ standing: AppStandingView = .listed, scopes: [AppScope]? = nil, expiresAtMs: UInt64? = nil
    ) -> AppSummaryView {
        AppSummaryView(
            appId: appId, standing: standing, scopes: scopes, expiresAtMs: expiresAtMs, appRecordPath: path(of: appId)
        )
    }

    private func path(of appId: Data) -> String {
        "/pub/pubky-dispatch/v1/apps/\(appId.hex).json"
    }

    private func authorizedApps(
        _ host: FakeAppHost, _ grants: Grants = Grants(), secretKeyHex: String = String(repeating: "11", count: 32)
    ) -> PaykitAuthorizedApps {
        PaykitAuthorizedApps(
            approval: host.approval(secretKeyHex: secretKeyHex),
            records: PaykitAppRecords(defaults: defaults),
            ownAppId: { self.ownAppId },
            endGrants: { _, path in
                host.record("grants")
                if !grants.errors.isEmpty {
                    throw grants.errors.removeFirst()
                }
                grants.ended.append(path)
                grants.onEnd()
            }
        )
    }

    // MARK: - List

    func testListShowsThisPhoneFirstAndEachAppWithItsState() async throws {
        let now = Date(timeIntervalSince1970: 1000)
        let host = FakeAppHost()
        host.apps = [
            summary(shopAppId, scopes: shopScopes, expiresAtMs: 1_001_000),
            summary(otherAppId, expiresAtMs: 1_000_000),
            summary(Data([4]), .revoking(atDispatch: false)),
            summary(Data([5]), .removed),
            summary(Data([6]), .unknown),
            summary(ownAppId, expiresAtMs: 1),
        ]
        let apps = authorizedApps(host)
        apps.records.setName("shop.test", of: shopAppId, identity: FakeAppHost.publicKey)

        let list = try await apps.load(now: now)

        XCTAssertEqual(list.map(\.appId), [ownAppId, shopAppId, otherAppId, Data([4]), Data([5]), Data([6])])
        XCTAssertEqual(list.map(\.status), [.thisDevice, .connected, .expired, .disconnected, .disconnected, .connected])
        XCTAssertEqual(list.map(\.name), [PubkySessionService.clientID, "shop.test", nil, nil, nil, nil])
        XCTAssertEqual(list[1].scopes, shopScopes)
        XCTAssertEqual(list[1].expiresAt, Date(timeIntervalSince1970: 1001))
    }

    /// Without a restart or a return to the app.
    func testAListThatIsReadAgainAfterANewerDocumentSaysWhoSigns() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        var apps = authorizedApps(host)
        await apps.approval.resume()
        let loaded = try await apps.load()
        XCTAssertEqual(loaded.count, 1)
        let changes = countAppListChanges()

        host.identityUpdates.note(in: [WalletEvent(id: Data([1]), owners: [], data: .account(event: .identityUpdated(version: 2)))])
        host.periodicWorkErrors = [.NotSigner]
        apps.approval.now = { Date() + 60 }
        await apps.approval.resume(onlyPending: true)
        XCTAssertEqual(changes(), 1)

        // As Paykit answers from its own records by then.
        host.appsErrors = [WalletError.NotSigner]
        do {
            _ = try await apps.load()
            XCTFail("The list still shows")
        } catch {
            let shown = AuthorizedAppsView.Content.apps(loaded).afterFailedLoad(error, keepsShown: true)
            XCTAssertEqual(shown, .otherSigner)
        }
        XCTAssertEqual(changes(), 1, "What the list found itself is no news to it")
    }

    func testFailedLoadIsNotAnEmptyList() async {
        let host = FakeAppHost()
        host.appsErrors = [WalletError.NotSigner]
        do {
            _ = try await authorizedApps(host).load()
            XCTFail("Expected the failure")
        } catch {
            XCTAssertNotNil(error as? WalletError)
        }

        host.isOpen = false
        host.opensWith = false
        do {
            _ = try await authorizedApps(host).load()
            XCTFail("Expected the failure")
        } catch {
            XCTAssertEqual(error as? PaykitAppApprovalError, .walletUnavailable)
        }
    }

    func testDamagedSignerRecordsShowOnlyWhenTheirRepairFails() async throws {
        let host = FakeAppHost()
        host.apps = [summary(ownAppId)]
        host.appsErrors = [WalletError.SignerRestoreRequired]
        let apps = authorizedApps(host)

        let listed = try await apps.load()
        XCTAssertEqual(listed.map(\.appId), [ownAppId])
        XCTAssertEqual(host.calls, ["restoreSigner"])

        host.appsErrors = [WalletError.SignerRestoreRequired]
        host.signerRestore = .failure(PaykitSignerRestoreUsed())
        do {
            _ = try await apps.load()
            XCTFail("Expected the failure")
        } catch {
            XCTAssertEqual(AuthorizedAppsView.Content(error), .failed)
        }
    }

    // MARK: - Disconnect

    /// So the screen with the button that finishes a takeover shows, not a list that fails for good.
    func testASignerThatCantGoOnWithoutATakeoverShowsAsOneElsewhere() async {
        let unfinished = WalletError.Recovery(failure: PaykitFakeFailure(code: "account_start_unfinished"))
        for failures in [[unfinished, unfinished], [WalletError.SignerRestoreRequired, .SignerRestoreRequired]] {
            let host = FakeAppHost()
            host.appsErrors = failures
            host.startErrors = [WalletError.SignerRestoreRequired]
            host.signerRestore = .failure(WalletError.SignerRestoreRequired)

            do {
                _ = try await authorizedApps(host).load()
                XCTFail("expected a failure")
            } catch WalletError.NotSigner {} catch {
                XCTFail("Unexpected error \(error)")
            }
        }
    }

    /// The list sends nothing, so the code is an unfinished step, such as a takeover cut short, which only the button's call finishes.
    func testAListThatAnUnfinishedStepRefusesShowsAsOneElsewhereForAKeyOfBitkitsOwn() async {
        let unavailable = WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_unavailable"))
        let saved = AdoptedPubkyReference.current
        defer { AdoptedPubkyReference.current = saved }
        for isLinked in [false, true] {
            AdoptedPubkyReference.current = isLinked ? (SharedPubkyKeychain.ringSourceApp, "pubky") : nil
            let host = FakeAppHost()
            host.appsErrors = [unavailable]

            do {
                _ = try await authorizedApps(host).load()
                XCTFail("expected a failure")
            } catch WalletError.NotSigner {
                XCTAssertFalse(isLinked, "A pubky linked from Ring has no button")
            } catch {
                XCTAssertTrue(isLinked, "Unexpected error \(error)")
            }
        }
    }

    /// The same code of the repairs before the list, which go over the network, only says that a server didn't answer.
    func testARepairWithoutAnAnswerIsNotTakenForAnUnfinishedStep() async {
        let unavailable = WalletError.RetryLater(failure: PaykitFakeFailure(code: "dispatch_unavailable"))
        let restore = FakeAppHost()
        restore.appsErrors = [WalletError.SignerRestoreRequired]
        restore.signerRestore = .failure(unavailable)
        let start = FakeAppHost()
        start.appsErrors = [WalletError.Recovery(failure: PaykitFakeFailure(code: "account_start_unfinished"))]
        start.startErrors = [unavailable]

        // Neither a pubky linked from Ring nor what another test noted decides it.
        let saved = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        defer { AdoptedPubkyReference.current = saved }

        for host in [restore, start] {
            var apps = authorizedApps(host)
            apps.approval.accountLoss = PaykitAccountLoss()
            do {
                _ = try await apps.load()
                XCTFail("expected a failure")
            } catch WalletError.RetryLater {} catch {
                XCTFail("Unexpected error \(error)")
            }
            XCTAssertNotEqual(host.isSignedElsewhere, true)
        }
    }

    /// Paykit refuses to remove this phone's earlier app, whose records its store has.
    func testThisPhonesRemovedAppLeavesTheListOnceItsGrantsEnded() async throws {
        let cases: [(String, AppStandingView, Bool, Bool)] = [
            ("its own, removed", .removed, true, true), ("still being removed", .revoking(atDispatch: true), true, false),
            ("another app's", .removed, false, false),
        ]
        for (name, standing, isNoted, leaves) in cases {
            let host = FakeAppHost()
            host.apps = [summary(ownAppId), summary(shopAppId, standing)]
            host.revokeErrors = [WalletError.ApprovalRefused, WalletError.ApprovalRefused]
            // Refused before anything is done.
            host.standingAfterRevoke = nil
            let grants = Grants()
            grants.errors = [PubkyServiceError.identityChanged]
            var apps = authorizedApps(host, grants)
            apps.approval.accountLoss = PaykitAccountLoss()
            apps.removedAppId = { _ in isNoted ? self.shopAppId : nil }
            defaults.removePersistentDomain(forName: suiteName)

            await apps.finishDisconnects()
            let unfinished = try await apps.load()
            XCTAssertEqual(unfinished.map(\.appId), [ownAppId, shopAppId], "\(name): its grants haven't ended")

            await apps.finishDisconnects()
            let listed = try await apps.load()

            XCTAssertEqual(listed.map(\.appId), leaves ? [ownAppId] : [ownAppId, shopAppId], name)
        }
    }

    func testDisconnectRemovesTheAppAndThenEndsItsGrants() async throws {
        let host = FakeAppHost()
        host.apps = [summary(ownAppId), summary(shopAppId)]
        let grants = Grants()
        let apps = authorizedApps(host, grants)

        try await apps.disconnect(shopAppId)

        XCTAssertEqual(host.calls, ["revoke", "grants"])
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])
        let list = try await apps.load()
        XCTAssertEqual(list.map(\.appId), [ownAppId])
        await apps.finishDisconnects()
        XCTAssertEqual(host.calls, ["revoke", "grants"])
    }

    func testDisconnectThatSavedNothingLeavesTheAppConnected() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        host.standingAfterRevoke = nil
        host.revokeErrors = [WalletError.Closed]
        let apps = authorizedApps(host)

        do {
            try await apps.disconnect(shopAppId)
            XCTFail("Expected the failure")
        } catch WalletError.Closed {}

        XCTAssertEqual(host.calls, ["revoke"])
        let list = try await apps.load()
        XCTAssertEqual(list.map(\.status), [.connected])
        await apps.finishDisconnects()
        XCTAssertEqual(host.calls, ["revoke"])
    }

    func testGrantsThatDidNotEndAreEndedTheNextTime() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        let grants = Grants()
        grants.errors = [PubkyError.Transport(reason: ""), PubkyError.Transport(reason: "")]
        let apps = authorizedApps(host, grants)

        try await apps.disconnect(shopAppId)
        var list = try await apps.load()
        XCTAssertEqual(list.map(\.status), [.disconnected])

        await apps.finishDisconnects()
        XCTAssertEqual(grants.ended, [])

        await apps.finishDisconnects()
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])
        list = try await apps.load()
        XCTAssertEqual(list, [])
    }

    /// Paykit keeps a revocation it could not finish, and the app can write at the homeserver until its grants end.
    func testGrantsEndAlsoWhileTheRemovalIsNotFinished() async throws {
        let cases: [(standing: AppStandingView, errors: [Error])] = [
            (.revoking(atDispatch: false), []),
            (.revoking(atDispatch: true), [WalletError.Closed]),
            (.removed, [WalletError.Closed]),
        ]
        for (standing, errors) in cases {
            let host = FakeAppHost()
            host.apps = [summary(shopAppId)]
            host.standingAfterRevoke = standing
            host.revokeErrors = errors
            let grants = Grants()
            let apps = authorizedApps(host, grants)

            try await apps.disconnect(shopAppId)

            XCTAssertEqual(grants.ended, [path(of: shopAppId)], "\(standing)")
            var list = try await apps.load()
            XCTAssertEqual(list.map(\.status), [.disconnected], "\(standing)")

            host.standingAfterRevoke = .removed
            await apps.finishDisconnects()
            list = try await apps.load()
            XCTAssertEqual(list, [], "\(standing)")
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    /// The start, the return to the front and each opened wallet finish them.
    func testDisconnectsAreFinishedOnceAtATime() async {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId, .removed)]
        var apps = authorizedApps(host)
        apps.endGrants = { [apps] _, _ in
            host.record("grants")
            await apps.finishDisconnects()
            throw PubkyError.Transport(reason: "")
        }

        await apps.finishDisconnects()
        XCTAssertEqual(host.calls, ["revoke", "grants"])

        await authorizedApps(host).finishDisconnects()
        XCTAssertEqual(host.calls, ["revoke", "grants", "revoke", "grants"], "What failed is tried again")
    }

    /// The user can leave the screen meanwhile and open it again.
    func testAnOpenListHearsOfADisconnect() async throws {
        let host = FakeAppHost()
        host.apps = [summary(ownAppId), summary(shopAppId)]
        let changes = countAppListChanges()

        try await authorizedApps(host).disconnect(shopAppId)

        XCTAssertEqual(changes(), 1)
    }

    func testAnOpenListHearsOfWhatEndsWithoutIt() async {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId, .removed)]
        let changes = countAppListChanges()

        await authorizedApps(host).finishDisconnects()
        XCTAssertEqual(changes(), 1)
        await authorizedApps(host).finishDisconnects()
        XCTAssertEqual(changes(), 1, "Nothing was left")

        await PaykitAppApproval.tell([
            ResumedAppApproval(appId: shopAppId, outcome: .completed), ResumedAppApproval(appId: otherAppId, outcome: .pending),
        ])
        XCTAssertEqual(changes(), 2)
    }

    /// One whose certificate is nowhere left has to connect again.
    func testAnAppThatAStartOfTheAccountCutOffLosesItsAccessAtOnce() async throws {
        let host = FakeAppHost()
        host.apps = [summary(ownAppId), summary(shopAppId)]
        let grants = Grants()
        let apps = authorizedApps(host, grants)
        // Just done, so by itself it isn't due again for a while.
        await apps.approval.resume()

        try await apps.approval.startAccountAgain(nil)
        host.apps[1].standing = .removed
        var list = try await apps.load()
        XCTAssertEqual(list.map(\.status), [.thisDevice, .disconnected])
        await apps.accountStartedAgain()

        XCTAssertEqual(host.calls, ["prepare", "resume", "startAgain", "prepare", "resume", "revoke", "grants"])
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])
        list = try await apps.load()
        XCTAssertEqual(list.map(\.appId), [ownAppId])
    }

    /// Where no copy of the identity was left, none is listed any more, so nothing of them ends.
    func testAnOpenListHearsOfAStartOfTheAccountThatLeftNoApps() async {
        let host = FakeAppHost()
        let changes = countAppListChanges()

        await authorizedApps(host).accountStartedAgain()

        XCTAssertEqual(changes(), 2, "Of the resume's end, and of the disconnects'")
    }

    /// It begins before the takeover is over. Only the look for a newer document waits for that.
    func testWhatATakeoverOfTheUsersLeftGoesOnAtItsEnd() async throws {
        let host = FakeAppHost()
        host.apps = [summary(ownAppId), summary(shopAppId, .removed)]
        let grants = Grants()
        var apps = authorizedApps(host, grants)
        let start = Date()
        apps.approval.now = { start }
        await apps.approval.resume()
        try await host.wallet?.takeOverSigning(identitySecret: Data(repeating: 0x11, count: 32))

        var ending = apps
        ending.approval.isTakingOver = { true }
        host.identityUpdates.note(in: [WalletEvent(id: Data([1]), owners: [], data: .account(event: .identityUpdated(version: 2)))])
        ending.approval.now = { start + 1 }
        await ending.accountStartedAgain()
        XCTAssertEqual(host.calls, ["prepare", "resume", "takeOver", "prepare", "resume", "revoke", "grants"])
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])

        apps.approval.now = { start + 61 }
        await apps.approval.resume(onlyPending: true)
        XCTAssertEqual(host.calls.suffix(2), ["prepare", "resume"], "The newer document is still looked at")
        XCTAssertEqual(host.calls.count, 9)
    }

    func testNamesKeptAtTheSameTimeAreAllKept() {
        let records = PaykitAppRecords(defaults: defaults)
        let ids = (0 ..< 200).map { Data([UInt8($0)]) }

        DispatchQueue.concurrentPerform(iterations: ids.count) { index in
            records.setName("shop \(index)", of: ids[index], identity: "pubky")
            records.setDisconnected(ids[index], identity: "pubky")
        }

        XCTAssertEqual(ids.compactMap { records.name(of: $0, identity: "pubky") }.count, ids.count)
        XCTAssertTrue(ids.allSatisfy { records.isDisconnected($0, identity: "pubky") })
    }

    func testFinishingDisconnectsTouchesOnlyWhatTheUserDisconnected() async {
        let host = FakeAppHost()
        host.apps = [summary(ownAppId), summary(shopAppId, expiresAtMs: 1), summary(otherAppId, .unknown, expiresAtMs: 1)]
        let grants = Grants()

        await authorizedApps(host, grants).finishDisconnects()

        XCTAssertEqual(host.calls, [])
        XCTAssertEqual(grants.ended, [])
    }

    /// Ring can end Bitkit's session while the wallet answers.
    func testFinishingDisconnectsEndsWithTheUseOfTheOwnKey() async {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId, .removed), summary(otherAppId, .removed)]
        let isHeldBack = OSAllocatedUnfairLock(initialState: false)
        let grants = Grants()
        grants.onEnd = { isHeldBack.withLock { $0 = true } }
        var apps = authorizedApps(host, grants)
        apps.approval.isOwnKeyHeldBack = { isHeldBack.withLock { $0 } }

        await apps.finishDisconnects()
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])

        isHeldBack.withLock { $0 = false }
        await apps.finishDisconnects()
        XCTAssertEqual(grants.ended, [path(of: shopAppId), path(of: otherAppId)])
    }

    /// As after a sign-out or wipe. The next open wallet of the pubky goes on.
    func testDisconnectEndsNothingMoreOnceThePaykitWalletCloses() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        host.onRevoke = { host.signOut() }
        let grants = Grants()
        let apps = authorizedApps(host, grants)

        try await apps.disconnect(shopAppId)

        XCTAssertEqual(host.calls, ["revoke"])
        XCTAssertFalse(apps.records.isDisconnected(shopAppId, identity: FakeAppHost.publicKey))

        host.onRevoke = {}
        await authorizedApps(host, grants).finishDisconnects()
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])
    }

    /// A sign-out or wipe waits only so long for the homeserver.
    func testDisconnectThatOutlastsItsWalletKeepsNothingOfTheApp() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        let grants = Grants()
        grants.onEnd = { host.wallet?.close() }
        let apps = authorizedApps(host, grants)

        try await apps.disconnect(shopAppId)

        XCTAssertEqual(grants.ended, [path(of: shopAppId)])
        XCTAssertFalse(apps.records.isDisconnected(shopAppId, identity: FakeAppHost.publicKey))
    }

    // MARK: - One app with two pubkys

    func testWhatIsKeptOfAnAppCountsOnlyForItsPubky() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        let apps = authorizedApps(host)
        apps.records.setName("shop.test", of: shopAppId, identity: FakeAppHost.publicKey)
        try await apps.disconnect(shopAppId)

        let otherHost = FakeAppHost()
        otherHost.apps = [summary(shopAppId)]
        let grants = Grants()
        let otherApps = authorizedApps(otherHost, grants, secretKeyHex: String(repeating: "22", count: 32))
        var list = try await otherApps.load()
        XCTAssertEqual(list.map(\.status), [.connected])
        XCTAssertEqual(list.map(\.name), [nil])

        otherHost.apps = [summary(shopAppId, .removed)]
        await otherApps.finishDisconnects()
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])
        list = try await otherApps.load()
        XCTAssertEqual(list, [])
    }

    func testAnAppThatIsStillConnectedIsAlwaysListed() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId), summary(otherAppId, .revoking(atDispatch: false))]
        let grants = Grants()
        let apps = authorizedApps(host, grants)
        for appId in [shopAppId, otherAppId] {
            apps.records.setDisconnected(appId, identity: FakeAppHost.publicKey)
        }

        let list = try await apps.load()
        await apps.finishDisconnects()

        XCTAssertEqual(list.map(\.status), [.connected, .disconnected])
        XCTAssertEqual(grants.ended, [path(of: otherAppId)])
    }

    /// The real call, which checks the path before it signs in: `/` would name what every app may use.
    func testGrantsAreEndedOnlyForAPathOfOneApp() async {
        for path in ["/", "pub/pubky-dispatch/v1/apps/", "/pub/../apps.json"] {
            do {
                try await PaykitAuthorizedApps().endGrants(String(repeating: "11", count: 32), path)
                XCTFail("Expected \(path) to be refused")
            } catch let PubkyError.InvalidInput(reason) {
                XCTAssertTrue(reason.contains("Pubky grant path"), reason)
            } catch {
                XCTFail("Unexpected error \(error)")
            }
        }
    }

    // MARK: - A pubky linked from Pubky Ring

    /// Reads the key as the wallet does: the one Ring shares, never that of an identity Bitkit held before.
    private func ringApps(_ host: FakeAppHost, _ grants: Grants = Grants(), sharedKey: String?) -> PaykitAuthorizedApps {
        var apps = authorizedApps(host, grants, secretKeyHex: sharedKey ?? String(repeating: "22", count: 32))
        apps.approval.secretKeyHex = {
            PaykitWalletService.heldSecretKeyHex(
                adopted: (SharedPubkyKeychain.ringSourceApp, "pubky"), storedKey: { String(repeating: "11", count: 32) },
                sharedKey: { _, _ in sharedKey }
            )
        }
        return apps
    }

    func testAppsOfAPubkyFromRingAreListedAndDisconnectedWithTheKeyRingShares() async throws {
        let sharedKey = String(repeating: "22", count: 32)
        let host = FakeAppHost()
        host.apps = [summary(ownAppId), summary(shopAppId)]
        var grantKeys: [String] = []
        var apps = ringApps(host, sharedKey: sharedKey)
        apps.endGrants = { secretKeyHex, _ in grantKeys.append(secretKeyHex) }

        var list = try await apps.load()
        XCTAssertEqual(list.map(\.appId), [ownAppId, shopAppId])
        try await apps.disconnect(shopAppId)
        list = try await apps.load()

        XCTAssertEqual(list.map(\.appId), [ownAppId])
        XCTAssertEqual(Set(host.identitySecrets), [sharedKey.hexaData])
        XCTAssertEqual(grantKeys, [sharedKey])
    }

    func testAppsOfAPubkyRingManagesAreNeitherListedNorDisconnectedHere() async {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        host.standingAfterRevoke = nil
        host.appsErrors = [WalletError.NotSigner, WalletError.NotSigner, WalletError.NotSigner]
        host.revokeErrors = [WalletError.NotSigner]
        let grants = Grants()
        let apps = ringApps(host, grants, sharedKey: String(repeating: "22", count: 32))

        for call in [{ _ = try await apps.load() }, { try await apps.disconnect(self.shopAppId) }] {
            do {
                try await call()
                XCTFail("Expected a refusal")
            } catch {
                XCTAssertEqual(AuthorizedAppsView.Content(error), .otherSigner)
            }
        }
        await apps.finishDisconnects()

        XCTAssertEqual(host.calls, ["revoke"])
        XCTAssertEqual(host.apps.map(\.standing), [.listed])
        XCTAssertEqual(grants.ended, [])
    }

    func testNothingIsListedOrDisconnectedOnceRingSharesTheKeyNoMore() async {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId, .removed)]
        let grants = Grants()
        let apps = ringApps(host, grants, sharedKey: nil)

        for call in [{ _ = try await apps.load() }, { try await apps.disconnect(self.shopAppId) }] {
            do {
                try await call()
                XCTFail("Expected a refusal")
            } catch {
                XCTAssertEqual(error as? PaykitAppApprovalError, .walletUnavailable)
            }
        }
        await apps.finishDisconnects()

        XCTAssertEqual(host.calls, [])
        XCTAssertEqual(host.identitySecrets, [])
        XCTAssertEqual(grants.ended, [])
    }

    // MARK: - The app's start

    func testFinishingDisconnectsDoesNotOpenThePaykitWallet() async {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId, .removed)]
        let apps = authorizedApps(host)
        host.isOpen = false

        await apps.finishDisconnects()

        XCTAssertEqual(host.calls, [])
    }
}

extension XCTestCase {
    /// How often an open list of the apps was told to read them again since this call.
    func countAppListChanges() -> () -> Int {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: PaykitAuthorizedApps.changedNotification, object: nil, queue: nil) { _ in
            count.withLock { $0 += 1 }
        }
        addTeardownBlock { NotificationCenter.default.removeObserver(observer) }
        return { count.withLock { $0 } }
    }
}
