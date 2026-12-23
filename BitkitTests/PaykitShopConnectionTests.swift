@testable import Bitkit
import BitkitCore
import CryptoKit
import LDKNode
import Network
import os
import Paykit
import XCTest

private let usdtAddress = "0x00112233445566778899aabbccddeeff00112233"

final class PaykitShopConnectionTests: XCTestCase {
    private var suiteName = ""
    private var defaults = UserDefaults.standard

    override func setUpWithError() throws {
        suiteName = "PaykitShopConnectionTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    @MainActor
    private func makeManager(_ node: ApprovalFakeWatchOnlyAccountNode = .init()) -> Bitkit.WatchOnlyAccountManager {
        Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
    }

    // MARK: - A pubky Pubky Ring manages

    @MainActor
    private func makeShop(
        _ manager: Bitkit.WatchOnlyAccountManager, _ ring: FakeRing, usdtAddress: String? = nil,
        deliver: @escaping @MainActor (FakeShopApproval.Message) async throws -> Void = { _ in XCTFail("Nothing must be sent") }
    ) -> FakeShopApproval {
        let shop = FakeShopApproval(manager: manager, usdtAddress: usdtAddress, ring: ring, deliver: deliver)
        shop.host.reviewErrors = [WalletError.NotSigner, WalletError.NotSigner]
        return shop
    }

    @MainActor
    func testRingApprovesTheShopBeforeAnythingIsShared() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        var sent: [FakeShopApproval.Message] = []
        let shop = makeShop(manager, ring) { sent.append($0) }

        let asked = try await shop.connect(shopTestAuthUrl())

        XCTAssertNil(asked)
        XCTAssertEqual(ring.opened.count, 1)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(manager.accounts.isEmpty)

        XCTAssertEqual(try shop.ring.receive(ring.returnLink("x-success"))?.ending, .approved)
        let outcome = try await shop.connect(shopTestAuthUrl())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(ring.opened.count, 1)
        XCTAssertEqual(shop.host.calls, ["review"])
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
        XCTAssertNotNil(try manager.reusableAccount(of: shopTestOwner()), "The shop's next link preselects its account")
        XCTAssertNil(try ring.state())
        XCTAssertNil(shop.ring.approvedLink)
    }

    @MainActor
    func testCancelOrErrorInRingSharesNothingAndTheLinkCanBeTriedAgain() async throws {
        for (name, ending) in [("x-cancel", PaykitRingShopApproval.Ending.cancelled), ("x-error", .failed)] {
            let (manager, ring) = (makeManager(), FakeRing())
            let shop = makeShop(manager, ring)
            _ = try await shop.connect(shopTestAuthUrl())

            XCTAssertEqual(try shop.ring.receive(ring.returnLink(name))?.ending, ending)
            XCTAssertTrue(manager.accounts.isEmpty)

            let asked = try await shop.connect(shopTestAuthUrl())
            XCTAssertNil(asked, name)
            XCTAssertEqual(ring.opened.count, 2, name)
            XCTAssertTrue(manager.accounts.isEmpty)
        }
    }

    @MainActor
    func testLinkRingWouldntReturnFromEndsWithNothingSavedOrSetUp() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        let shop = makeShop(manager, ring)
        _ = try await shop.connect(shopTestAuthUrl(shop: 8))
        let earlier = try XCTUnwrap(ring.state())

        do {
            _ = try await shop.connect(shopTestAuthUrl() + "&x-success=https%3A%2F%2Fshop.test")
            XCTFail("Expected the link to be refused")
        } catch {
            XCTAssertTrue(pubkyAuthEndsShopLink(error))
            XCTAssertEqual(pubkyAuthApprovalFailureDescription(error), t("pubky_auth__service_sign_in_again"))
        }

        XCTAssertEqual(ring.opened.count, 1, "Only the earlier link opened Ring")
        XCTAssertEqual(try ring.state(), earlier)
        XCTAssertTrue(manager.accounts.isEmpty)
    }

    @MainActor
    func testNothingIsSharedWhenRingDoesntOpenOrTheUserLeft() async {
        for isMissing in [true, false] {
            let (manager, ring) = (makeManager(), FakeRing())
            ring.opens = !isMissing
            let shop = makeShop(manager, ring)
            if !isMissing {
                shop.visit.end()
            }

            do {
                try await shop.connect(shopTestAuthUrl())
                XCTFail("Expected the approval to end")
            } catch {
                // Someone who left hears nothing of it.
                XCTAssertTrue(isMissing ? error as? PaykitRingShopApproval.Ending == .failed : error is CancellationError, "\(error)")
            }

            XCTAssertEqual(ring.opened.count, isMissing ? 1 : 0)
            XCTAssertNil(try ring.state())
            XCTAssertTrue(manager.accounts.isEmpty)
        }
    }

    @MainActor
    func testDeliveryThatFailsAfterRingApprovedSendsTheSameBytesWithoutRing() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        var sent: [Data] = []
        let shop = makeShop(manager, ring, usdtAddress: usdtAddress) {
            sent.append($0.bytes)
            if sent.count == 1 {
                throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
            }
        }
        let url = shopTestAuthUrl(claim: .bitcoinAndUsdt)
        _ = try await shop.connect(url)
        _ = try shop.ring.receive(ring.returnLink("x-success"))

        do {
            _ = try await shop.connect(url)
            XCTFail("Expected the delivery to fail")
        } catch PubkyCompanionClaimError.RelayDeliveryFailure {}
        XCTAssertEqual(try ring.state()?.step, .approved)
        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing])
        let outcome = try await shop.connect(url)

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, sent.last)
        XCTAssertEqual(ring.opened.count, 1)
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
        XCTAssertNil(try ring.state())
    }

    /// The user opened another shop's link meanwhile, and Ring has that one now.
    @MainActor
    func testAShopThatEndsLeavesTheOneRingHasNow() async throws {
        let other = shopTestAuthUrl(shop: 8)
        let failures: [Error?] = [nil, PubkyCompanionClaimError.EncryptionFailure(reason: "")]
        for failure in failures {
            let (manager, ring) = (makeManager(), FakeRing())
            var openOther: (() async throws -> Void)?
            let shop = makeShop(manager, ring) { _ in
                try await openOther?()
                if let failure {
                    throw failure
                }
            }
            let approval = shop.ring
            openOther = { try await approval.ask(link: other, pubky: ring.pubky, choice: .init(accountName: "Other")) }
            _ = try await shop.connect(shopTestAuthUrl())
            _ = try approval.receive(ring.returnLink("x-success"))

            _ = try? await shop.connect(shopTestAuthUrl())

            XCTAssertEqual(try ring.state()?.link, other)
            XCTAssertEqual(try approval.receive(ring.returnLink("x-success"))?.ending, .approved)
        }
    }

    /// Bitkit was closed while Ring had the link: the choice made before counts, whatever the new sheet has.
    /// Ring approved Bitkit itself behind the lock screen, and then Bitkit signs for the pubky.
    @MainActor
    func testShopBitkitApprovesItselfLeavesNothingWaitingForRing() async throws {
        let ring = FakeRing()
        try ring.save(.init(
            link: shopTestAuthUrl(), pubky: ring.pubky, returnNonce: "n", expiresAt: ring.now + 1,
            choice: .init(accountName: "paykit account"), step: .signingIn
        ))
        let shop = FakeShopApproval(manager: makeManager(), ring: ring)
        XCTAssertEqual(shop.ring.signedIn()?.ending, .signedIn)

        let outcome = try await shop.connect(shopTestAuthUrl())

        XCTAssertEqual(outcome, .completed)
        XCTAssertNil(shop.ring.approvedLink)
        XCTAssertNil(try ring.state())
    }

    @MainActor
    func testRingsApprovalIsKeptUntilTheSetupIsFinished() async throws {
        let ring = FakeRing()
        // The saved account is gone once the shop has it.
        let shop = makeShop(makeManager(), ring) { [defaults] _ in Bitkit.WatchOnlyAccountStore.clear(defaults: defaults) }
        _ = try await shop.connect(shopTestAuthUrl())
        _ = try shop.ring.receive(ring.returnLink("x-success"))

        do {
            try await shop.connect(shopTestAuthUrl())
            XCTFail("Expected the setup to fail")
        } catch {}

        XCTAssertEqual(try ring.state()?.step, .approved)
    }

    @MainActor
    func testRelaunchedAppSharesWhatTheUserChose() async throws {
        let choices: [(String?, Bool)] = [(usdtAddress, false), (nil, true)]
        for (address, isUnconfirmed) in choices {
            defaults.removePersistentDomain(forName: suiteName)
            let (manager, ring) = (makeManager(), FakeRing())
            try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(shop: 8))
            let account = try XCTUnwrap(manager.accounts.first)
            let url = shopTestAuthUrl(claim: .bitcoinAndUsdt)
            _ = try await makeShop(manager, ring, usdtAddress: address).connect(url, accountId: account.id)
            let returned = try ring.returnLink(isUnconfirmed ? "x-error" : "x-success", code: isUnconfirmed ? "dispatch-pending/unconfirmed" : nil)

            var sent: [FakeShopApproval.Message] = []
            var shop = makeShop(manager, ring) { sent.append($0) }
            shop.currentUsdtAddress = { usdtAddress }
            XCTAssertEqual(shop.ring.receive(returned)?.link, url)
            let outcome = try await shop.connect(url)

            XCTAssertEqual(outcome, isUnconfirmed ? .unconfirmed : .completed)
            XCTAssertEqual(sent.map(\.account), try [Bitkit.WatchOnlyAccountClaimCodec.encode(record: account)])
            XCTAssertEqual(sent.first?.usdtAddress, address?.dropFirst(2).hexaData)
            XCTAssertEqual(manager.accounts.map(\.id), [account.id])
            XCTAssertEqual(ring.opened.count, 1)
            XCTAssertNil(try ring.state())
        }
    }

    /// The shop has the account either way, so its setup is done, though Ring couldn't confirm its own part.
    @MainActor
    func testUnconfirmedApprovalStillSharesTheAccount() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        var sent = 0
        let shop = makeShop(manager, ring) { _ in sent += 1 }
        _ = try await shop.connect(shopTestAuthUrl())
        _ = try shop.ring.receive(ring.returnLink("x-error", code: "dispatch-pending/unconfirmed"))

        let outcome = try await shop.connect(shopTestAuthUrl())

        XCTAssertEqual(outcome, .unconfirmed)
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    @MainActor
    func testRingIsAskedOnlyForAPubkyItSignsFor() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        let ownShop = FakeShopApproval(manager: manager, ring: ring)

        let outcome = try await ownShop.connect(shopTestAuthUrl())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(ownShop.host.calls.filter { $0 == "approve" }.count, 1)

        ring.isLinked = false
        do {
            _ = try await makeShop(manager, ring).connect(shopTestAuthUrl(shop: 8))
            XCTFail("Expected a refusal")
        } catch WalletError.NotSigner {}
        XCTAssertEqual(ring.opened, [])
    }

    @MainActor
    func testLinkForAnotherPubkyOrWithAChangedAddressIsRefusedBeforeRingOpens() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        let other = try PaykitShopConnection.Seller(secretKeyHex: otherSellerSecretKeyHex).pubky
        let named = makeShop(manager, ring)
        await assertThrows(PubkyAuthRequestError.signerMismatch(expectedSigner: other)) {
            try await named.connect(shopTestAuthUrl() + "&spk=\(other)")
        }
        XCTAssertEqual(named.host.calls, [])

        var changed = makeShop(manager, ring, usdtAddress: usdtAddress)
        changed.currentUsdtAddress = { "0x2222222222222222222222222222222222222222" }
        await assertThrows(PubkyAuthRequestError.invalidPaymentDetails) {
            try await changed.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt))
        }
        XCTAssertEqual(ring.opened, [])

        let asked = try await makeShop(manager, ring).connect(shopTestAuthUrl() + "&spk=\(ring.pubky)")
        XCTAssertNil(asked)
        XCTAssertEqual(ring.opened.count, 1)
        XCTAssertTrue(manager.accounts.isEmpty)
    }

    /// A sign-out during the read of the address has forgotten what Ring had, and nothing may save it again.
    @MainActor
    func testRingGetsNoShopOnceThePaykitWalletClosed() async {
        let (manager, ring) = (makeManager(), FakeRing())
        var shop = makeShop(manager, ring, usdtAddress: usdtAddress)
        shop.currentUsdtAddress = { [host = shop.host] in
            host.signOut()
            return usdtAddress
        }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) {
            try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt))
        }

        XCTAssertEqual(ring.opened, [])
        XCTAssertNil(try ring.state())
    }

    /// Ring took over the signing after Bitkit had made the answer itself.
    @MainActor
    func testRetryRingHasToApproveKeepsTheAccountOfItsAnswer() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        let shop = FakeShopApproval(manager: manager, usdtAddress: usdtAddress, ring: ring) { _ in
            throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
        }
        let url = shopTestAuthUrl(claim: .bitcoinAndUsdt)
        await assertDeliveryFails { try await shop.connect(url) }
        shop.host.reviewErrors = [WalletError.NotSigner]

        let asked = try await shop.connect(url, hasChoice: false)

        XCTAssertNil(asked)
        XCTAssertEqual(try ring.state()?.choice.accountId, manager.accounts.first?.id)
        XCTAssertNil(try ring.state()?.choice.usdtAddress)
    }

    @MainActor
    func testShopWithoutAClaimIsDoneOnceRingApprovedIt() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        let shop = makeShop(manager, ring)
        let asked = try await shop.connect(shopTestAuthUrl(claim: nil))
        XCTAssertNil(asked)
        _ = try shop.ring.receive(ring.returnLink("x-success"))

        let outcome = try await shop.connect(shopTestAuthUrl(claim: nil))

        XCTAssertEqual(outcome, .completed)
        XCTAssertTrue(manager.accounts.isEmpty)
        XCTAssertNil(try ring.state())
    }

    // MARK: - The answer

    /// The server's own test vector for the USDT statement. Its seller is the test identity.
    @MainActor
    func testAnswerIsWhatTheServerReads() async throws {
        let requestHash = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f".hexaData
        let sellerKey = "d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c9778737".hexaData
        let signedUsdt = "0000001d7061796b69742d7365727665722f76312f757364742d6164647265737300000020000102030405060708090a0b0c0d0e0f10" +
            "1112131415161718191a1b1c1d1e1f00000020d04ab232742bb4ab3a1368bd4615e4e6d0224ab71a016baf8520a332c97787370000001400112233" +
            "445566778899aabbccddeeff00112233"
        let usdtSignature = "a4a64b95b19f486639157d77aac4a6bf2fd8c16cf7a06c1f9b569f5c8d37db29c3538f6bce961edfa8a5037cdfb6caab100abbbc1d79c423" +
            "e8930dcb1964cd01"
        let manager = makeManager()
        var statements: [(label: String, fields: [Data])] = []
        var shared: FakeShopApproval.Message?
        var shop = FakeShopApproval(manager: manager, usdtAddress: usdtAddress) { shared = $0 }
        shop.requestHash = requestHash
        shop.sign = { label, fields in
            statements.append((label, fields))
            let isUsdt = label == "paykit-server/v1/usdt-address"
            return isUsdt ? usdtSignature.hexaData : Data(repeating: 0xAC, count: 64)
        }

        try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt))

        let account = try Bitkit.WatchOnlyAccountClaimCodec.encode(record: XCTUnwrap(manager.accounts.first))
        XCTAssertEqual(account.count, 84)
        XCTAssertEqual(statements.map(\.label), ["paykit-server/v1/watch-only-account", "paykit-server/v1/usdt-address"])
        XCTAssertEqual(statements.first?.fields, [requestHash, sellerKey, account])
        XCTAssertEqual(statements.last.map { FakeShopApproval.signedBytes($0.label, $0.fields).hex }, signedUsdt)
        XCTAssertEqual(
            shared?.bytes,
            Data([2]) + account + Data(repeating: 0xAC, count: 64) + FakeShopApproval.certificate + usdtAddress.dropFirst(2).hexaData +
                usdtSignature.hexaData
        )
        XCTAssertLessThanOrEqual(shared?.bytes.count ?? .max, 2008)
    }

    @MainActor
    func testUsdtAddressThatIsNotTwentyBytesIsNotSent() async {
        let manager = makeManager()
        let twentyBytes = String(repeating: "11", count: 20)
        let addresses = [
            "0x1111", "", twentyBytes, "0xzz" + twentyBytes.dropFirst(2), "11" + twentyBytes, "0x" + twentyBytes.dropLast(),
            "0x" + twentyBytes + "zz",
        ]
        for address in addresses {
            let shop = FakeShopApproval(manager: manager, usdtAddress: address) { _ in XCTFail("\(address) must not be sent") }
            await assertThrows(PubkyAuthRequestError.invalidPaymentDetails) {
                try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt))
            }
            XCTAssertFalse(shop.host.calls.contains("approve"))
        }
    }

    // MARK: - The delivery

    /// Each channel is the one the server reads: the BLAKE3 hash of the claim, "|" and the link's secret, in base64url.
    @MainActor
    func testTheRelayGetsTheMessageEncryptedOnTheChannelOfItsClaim() async throws {
        let relay = try await LoopbackRelay(answer: "200 OK")
        let message = Data(repeating: 0xAB, count: 2008)

        try await PaykitShopConnection().deliver(relay.link(.watchOnlyAccountV1), .watchOnlyAccountV1, message)
        try await PaykitShopConnection().deliver(relay.link(.bitcoinAndUsdt), .bitcoinAndUsdt, message)

        XCTAssertEqual(relay.requests.map(\.line), [
            "POST /inbox/zTrniJh5_gbdfPP7qOyc3j8SWdguwh1wJEgpYO2GXKA HTTP/1.1",
            "POST /inbox/_VoK_tiMvgNh0RL7BHxa3f4zOAmDJ3d9voNRjU5ej5c HTTP/1.1",
        ])
        for body in relay.requests.map(\.body) {
            XCTAssertEqual(body.count, 24 + message.count + 16, "The nonce, the message and its tag")
            XCTAssertNil(body.range(of: message.prefix(16)), "It is encrypted")
        }
    }

    @MainActor
    func testOnlyADeliveryThatReachedTheRelayMayHaveArrived() async throws {
        let relay = try await LoopbackRelay(answer: "500 Internal Server Error")
        let link = relay.link(.watchOnlyAccountV1)
        func isBeforeSending(_ claim: PubkyAuthClaim, _ message: Data) async -> Bool? {
            do {
                try await PaykitShopConnection().deliver(link, claim, message)
                return nil
            } catch {
                return PaykitShopConnection.isBeforeSending(error)
            }
        }

        let refused = await isBeforeSending(.watchOnlyAccountV1, Data([2]))
        XCTAssertEqual(refused, false)
        XCTAssertEqual(relay.requests.count, 1)

        let forAnotherClaim = await isBeforeSending(.bitcoinAndUsdt, Data([2]))
        let tooLong = await isBeforeSending(.watchOnlyAccountV1, Data(count: 2009))
        XCTAssertEqual(forAnotherClaim, true)
        XCTAssertEqual(tooLong, true)
        XCTAssertEqual(relay.requests.count, 1, "Nothing more was sent")
    }

    // MARK: - The order

    @MainActor
    func testAccountIsSavedWithItsShopAndTrackedBeforeItIsSent() async throws {
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = makeManager(node)
        var host: FakeAppHost?
        let shop = FakeShopApproval(manager: manager) { [defaults] _ in
            let saved = try XCTUnwrap(Bitkit.WatchOnlyAccountStore.load(defaults: defaults).first)
            XCTAssertEqual(saved.shop, try shopTestOwner())
            XCTAssertEqual(saved.setupState, .authorizing)
            XCTAssertEqual(node.trackingChanges, [true])
            XCTAssertEqual(host?.calls.contains("approve"), false)
        }
        host = shop.host

        try await shop.connect(shopTestAuthUrl())

        XCTAssertEqual(shop.host.calls.filter { $0 == "approve" }.count, 1)
        XCTAssertEqual(manager.accounts.first?.setupState, .active)
    }

    @MainActor
    func testNoAccountIsMadeWhileThePaykitWalletIsClosed() async {
        let manager = makeManager()
        let shop = FakeShopApproval(manager: manager) { _ in XCTFail("Nothing must be sent") }
        shop.host.isOpen = false
        shop.host.opensWith = false

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { try await shop.connect(shopTestAuthUrl()) }
        XCTAssertTrue(manager.accounts.isEmpty)
    }

    @MainActor
    func testNoNameIsKeptOnceThePaykitWalletCloses() async {
        let shop = FakeShopApproval(manager: makeManager())
        shop.records.defaults.removePersistentDomain(forName: FakeShopApproval.recordsSuite)
        shop.host.onApps = { [host = shop.host] in host.wallet?.close() }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { try await shop.connect(shopTestAuthUrl(claim: nil)) }

        XCTAssertNil(shop.records.name(of: Data(repeating: 7, count: 16), identity: FakeAppHost.publicKey))
    }

    /// As after a sign-out or wipe: another pubky's wallet can be open by then.
    @MainActor
    func testNothingIsSignedOrSentOnceThePaykitWalletCloses() async {
        let manager = makeManager()
        var shop = FakeShopApproval(manager: manager) { _ in XCTFail("Nothing must be sent") }
        shop.sign = { _, _ in
            XCTFail("Nothing must be signed")
            return Data()
        }
        shop.host.onReview = { [host = shop.host] in host.wallet?.close() }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { try await shop.connect(shopTestAuthUrl()) }
        XCTAssertTrue(manager.accounts.isEmpty, "No account is made either")
        XCTAssertEqual(shop.host.calls, ["review"])
    }

    @MainActor
    func testAnActiveAccountStaysAsItIsOnceThePaykitWalletCloses() async throws {
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = makeManager(node)
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl())
        let (accounts, tracked) = (manager.accounts, node.trackingChanges)
        let shop = FakeShopApproval(manager: manager) { _ in XCTFail("Nothing must be sent") }
        shop.host.onReview = { [host = shop.host] in host.wallet?.close() }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) {
            try await shop.connect(shopTestAuthUrl(secret: otherSecret, shop: 8), accountId: accounts.first?.id)
        }

        XCTAssertEqual(manager.accounts, accounts)
        XCTAssertEqual(node.trackingChanges, tracked)
    }

    @MainActor
    func testOnlyTheWalletOfTheApprovalSignsBothStatements() async {
        let manager = makeManager()
        var shop = FakeShopApproval(manager: manager, usdtAddress: usdtAddress) { _ in XCTFail("Nothing must be sent") }
        var signed: [String] = []
        shop.sign = { [host = shop.host] label, _ in
            signed.append(label)
            host.wallet?.close()
            return Data(count: 64)
        }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt)) }

        XCTAssertEqual(signed, [PaykitShopConnection.accountLabel])
        XCTAssertEqual(manager.accounts.map(\.isTrackingEnabled), [false])
    }

    @MainActor
    func testAKeptAnswerIsNotSentOnceThePaykitWalletCloses() async {
        let manager = makeManager()
        var sent = 0
        let shop = FakeShopApproval(manager: manager) { _ in
            sent += 1
            throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
        }
        await assertDeliveryFails { try await shop.connect(shopTestAuthUrl()) }
        shop.host.onReview = { [host = shop.host] in host.wallet?.close() }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { try await shop.connect(shopTestAuthUrl()) }

        XCTAssertEqual(sent, 1)
    }

    @MainActor
    func testLinkPaykitRefusesGetsNothing() async {
        let manager = makeManager()
        let shop = FakeShopApproval(manager: manager) { _ in XCTFail("Nothing must be sent") }
        shop.host.reviewErrors = [WalletError.InvalidInput(field: "sign-in link relay")]

        do {
            try await shop.connect(shopTestAuthUrl())
            XCTFail("Expected the link to be refused")
        } catch WalletError.InvalidInput(field: "sign-in link relay") {
            XCTAssertTrue(manager.accounts.isEmpty)
            XCTAssertEqual(shop.host.calls, ["review"])
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    @MainActor
    func testNothingIsSharedForAPubkyAnotherAppManages() async {
        let manager = makeManager()
        let shop = FakeShopApproval(manager: manager) { _ in XCTFail("Nothing must be sent") }
        shop.host.reviewErrors = [WalletError.NotSigner]

        do {
            try await shop.connect(shopTestAuthUrl())
            XCTFail("Expected a refusal")
        } catch WalletError.NotSigner {
            XCTAssertTrue(manager.accounts.isEmpty)
            XCTAssertEqual(shop.host.calls, ["review"])
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    @MainActor
    func testNothingIsSharedWhileTheKeyOfThePubkyCantBeRead() async {
        let manager = makeManager()
        let shop = FakeShopApproval(manager: manager, secretKeyHex: nil) { _ in XCTFail("Nothing must be sent") }

        await assertThrows(PaykitAppApprovalError.walletUnavailable) { try await shop.connect(shopTestAuthUrl()) }
        XCTAssertTrue(manager.accounts.isEmpty)
        XCTAssertEqual(shop.host.calls, [])
    }

    @MainActor
    func testShopWithoutAClaimIsApprovedWithoutAnAccount() async throws {
        let manager = makeManager()
        let shop = FakeShopApproval(manager: manager) { _ in XCTFail("The link asks for no answer") }

        try await shop.connect(shopTestAuthUrl(claim: nil))

        XCTAssertEqual(shop.host.calls.filter { $0 == "approve" }.count, 1)
        XCTAssertTrue(manager.accounts.isEmpty)
    }

    // MARK: - Two shops under one label

    @MainActor
    func testShopWithTheLabelOfAConnectedOneIsRefusedBeforeAnythingIsShared() async {
        for claim in [PubkyAuthClaim.watchOnlyAccountV1, nil] {
            let manager = makeManager()
            let shop = FakeShopApproval(manager: manager) { _ in XCTFail("Nothing must be sent") }
            shop.host.apps = [connectedShop(8, label: "shop-1")]

            await assertThrows(PaykitAppApprovalError.labelTaken) { try await shop.connect(shopTestAuthUrl(claim: claim)) }

            XCTAssertTrue(manager.accounts.isEmpty)
            XCTAssertEqual(shop.host.calls, ["review"])
        }
    }

    @MainActor
    func testLabelIsFreeForItsOwnShopAndAfterADisconnect() async throws {
        let others = [
            connectedShop(7, label: "shop-1"),
            connectedShop(8, label: "shop-2"),
            connectedShop(8, label: "shop-1", .revoking(atDispatch: false)),
            connectedShop(8, label: "shop-1", .removed),
        ]
        for other in others {
            let shop = FakeShopApproval(manager: makeManager())
            shop.host.apps = [other]

            let outcome = try await shop.connect(shopTestAuthUrl())

            XCTAssertEqual(outcome, .completed, "\(other.standing)")
        }
    }

    @MainActor
    func testApprovedShopKeepsTheNameItGaveItself() async throws {
        let shop = FakeShopApproval(manager: makeManager())
        try await shop.connect(shopTestAuthUrl())
        XCTAssertEqual(shop.records.name(of: Data(repeating: 7, count: 16), identity: FakeAppHost.publicKey), "shop.test")
    }

    @MainActor
    func testShopGetsItsNameOnlyOnceItIsApproved() async throws {
        UserDefaults.standard.removePersistentDomain(forName: FakeShopApproval.recordsSuite)
        let ring = FakeRing()
        let shop = makeShop(makeManager(), ring) { _ in }
        let name = { shop.records.name(of: Data(repeating: 7, count: 16), identity: FakeAppHost.publicKey) }
        let changes = countAppListChanges()

        _ = try await shop.connect(shopTestAuthUrl())
        XCTAssertNil(name(), "Ring only has the link")
        XCTAssertEqual(changes(), 0)

        _ = try shop.ring.receive(ring.returnLink("x-success"))
        try await shop.connect(shopTestAuthUrl())
        XCTAssertEqual(name(), "shop.test")
        XCTAssertEqual(changes(), 1, "An open list shows it")
    }

    private func connectedShop(_ shop: UInt8, label: String, _ standing: AppStandingView = .listed) -> AppSummaryView {
        AppSummaryView(
            appId: Data(repeating: shop, count: 16), standing: standing,
            scopes: [.requestLabel(label: label), .settlements, .contacts], expiresAtMs: 1, appRecordPath: "/pub/\(shop)"
        )
    }

    // MARK: - Trying again

    @MainActor
    func testRelayFailureSendsTheSameBytesAgain() async throws {
        let manager = makeManager()
        var sent: [Data] = []
        var signed = 0
        var shop = FakeShopApproval(manager: manager, usdtAddress: usdtAddress) {
            sent.append($0.bytes)
            if sent.count == 1 {
                throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
            }
        }
        shop.sign = { _, _ in
            signed += 1
            return Data(repeating: UInt8(signed), count: 64)
        }
        let url = shopTestAuthUrl(claim: .bitcoinAndUsdt)

        do {
            try await shop.connect(url)
            XCTFail("Expected the delivery to fail")
        } catch PubkyCompanionClaimError.RelayDeliveryFailure {}
        XCTAssertFalse(shop.host.calls.contains("approve"))
        XCTAssertEqual(try shop.answer(for: url)?.sharesUsdt, true)
        // The shop may have the account already, so it stays watched.
        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing])
        XCTAssertEqual(manager.accounts.map(\.isTrackingEnabled), [true])

        // The address the wallet gives next doesn't change what was already made.
        shop.currentUsdtAddress = { "0x2222222222222222222222222222222222222222" }
        try await shop.connect(url)

        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, sent.last)
        XCTAssertEqual(signed, 2)
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    /// The same pubky can sign in again while the link still works.
    @MainActor
    func testNoAnswerIsKeptAfterASignOut() async throws {
        let shop = FakeShopApproval(manager: makeManager()) { _ in throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "") }
        await assertDeliveryFails { try await shop.connect(shopTestAuthUrl()) }
        XCTAssertNotNil(try shop.answer(for: shopTestAuthUrl()))

        shop.host.signOut()

        XCTAssertNil(try shop.answer(for: shopTestAuthUrl()))
    }

    /// The sheet of a retry asked nothing, and the wallet can close and open again while it is open.
    @MainActor
    func testARetryWhoseAnswerIsGoneNeedsTheUsersChoice() async throws {
        let manager = makeManager()
        let url = shopTestAuthUrl(claim: .bitcoinAndUsdt)
        var sent: [Data] = []
        let shop = FakeShopApproval(manager: manager, usdtAddress: usdtAddress) {
            sent.append($0.bytes)
            if sent.count == 1 {
                throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
            }
        }
        await assertDeliveryFails { try await shop.connect(url) }

        let reopened = FakeShopApproval(manager: manager, usdtAddress: usdtAddress) { _ in XCTFail("Nothing must be sent") }
        do {
            _ = try await reopened.connect(url, hasChoice: false)
            XCTFail("Expected the user to be asked first")
        } catch is CancellationError {}
        XCTAssertFalse(reopened.host.calls.contains("approve"))
        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing])

        _ = try await shop.connect(url, hasChoice: false)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, sent.last)
    }

    /// The Bitcoin wallet is switched after the answer was found.
    @MainActor
    func testAnAnswerWhoseAccountIsGoneIsNotSentForAnother() async throws {
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = makeManager(node)
        var sent = 0
        let shop = FakeShopApproval(manager: manager) { _ in
            sent += 1
            throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
        }
        await assertDeliveryFails { try await shop.connect(shopTestAuthUrl()) }
        node.nextWalletIndex = 1

        do {
            _ = try await shop.connect(shopTestAuthUrl())
            XCTFail("Expected the account to be missing")
        } catch Bitkit.WatchOnlyAccountError.authorizationAccountMissing {}

        XCTAssertEqual(sent, 1)
        XCTAssertEqual(manager.accounts.count, 1)
    }

    @MainActor
    func testAnAnswerIsOnlyForItsOwnClaim() async throws {
        var sent: [FakeShopApproval.Message] = []
        var shop = FakeShopApproval(manager: makeManager(), usdtAddress: usdtAddress) {
            sent.append($0)
            if sent.count == 1 {
                throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
            }
        }
        shop.requestHash = Data(repeating: 1, count: 32)
        await assertDeliveryFails { try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt)) }
        XCTAssertNil(try shop.answer(for: shopTestAuthUrl(claim: nil)))

        try await shop.connect(shopTestAuthUrl(claim: .watchOnlyAccountV1))

        XCTAssertEqual(sent.map { $0.usdtAddress == nil }, [false, true])
    }

    @MainActor
    func testAnAnswerIsOnlyForItsOwnBitcoinWallet() async throws {
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = makeManager(node)
        let shop = FakeShopApproval(manager: manager) { _ in throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "") }
        await assertDeliveryFails { try await shop.connect(shopTestAuthUrl()) }

        node.currentWalletIndex = 1

        XCTAssertNil(try shop.answer(for: shopTestAuthUrl()))
    }

    @MainActor
    func testAKeptAnswerSendsNoUsdtAddressOnceUsdtIsOff() async throws {
        let manager = makeManager()
        var sent: [FakeShopApproval.Message] = []
        var shop = FakeShopApproval(manager: manager, usdtAddress: usdtAddress) {
            sent.append($0)
            if sent.count == 1 {
                throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
            }
        }
        let url = shopTestAuthUrl(claim: .bitcoinAndUsdt)
        await assertDeliveryFails { try await shop.connect(url) }

        shop.isUsdtEnabled = { false }
        try await shop.connect(url)

        XCTAssertEqual(sent.map { $0.usdtAddress == nil }, [false, true])
        XCTAssertEqual(sent.first?.account, sent.last?.account)
        XCTAssertEqual(try shop.answer(for: url)?.sharesUsdt, false)
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    @MainActor
    func testDeliveredAnswerIsNotSentAgain() async throws {
        let manager = makeManager()
        var sent = 0
        var shop = FakeShopApproval(manager: manager, outcome: .failure(WalletError.Closed)) { _ in sent += 1 }

        do {
            try await shop.connect(shopTestAuthUrl())
            XCTFail("Expected the approval to fail")
        } catch WalletError.Closed {}
        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing])

        shop.outcome = .success(.completed)
        try await shop.connect(shopTestAuthUrl())

        XCTAssertEqual(sent, 1)
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    @MainActor
    func testApprovalPaykitKeptAfterAnErrorFinishesTheSetup() async throws {
        let manager = makeManager()
        let shop = FakeShopApproval(manager: manager, outcome: .failure(WalletError.Storage(failure: .Full)))
        await shop.approval.resume()
        shop.host.resumed = [ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: .completed)]

        let outcome = try await shop.connect(shopTestAuthUrl())

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(shop.host.approvedReviews, [1])
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    @MainActor
    func testAnswerThatWasNeverSentIsForgotten() async {
        for error: PubkyCompanionClaimError in [.InvalidAuthUrl(reason: ""), .InvalidClaim(reason: ""), .EncryptionFailure(reason: "")] {
            let manager = makeManager()
            let shop = FakeShopApproval(manager: manager) { _ in throw error }

            do {
                try await shop.connect(shopTestAuthUrl())
                XCTFail("Expected \(error)")
            } catch {
                XCTAssertTrue(pubkyAuthEndsShopLink(error))
            }

            XCTAssertNil(try shop.answer(for: shopTestAuthUrl()))
            XCTAssertFalse(shop.host.calls.contains("approve"))
            XCTAssertEqual(manager.accounts.map(\.setupState), [.pendingDelivery])
            XCTAssertEqual(manager.accounts.map(\.isTrackingEnabled), [false])
        }
    }

    /// The first delivery may have reached the shop.
    @MainActor
    func testAKeptAnswerStaysWhenItsRetryIsNeverSent() async throws {
        let manager = makeManager()
        var failures: [PubkyCompanionClaimError] = [.RelayDeliveryFailure(reason: ""), .EncryptionFailure(reason: "")]
        let shop = FakeShopApproval(manager: manager) { _ in throw failures.removeFirst() }

        for _ in 1 ... 2 {
            do {
                try await shop.connect(shopTestAuthUrl())
                XCTFail("Expected the delivery to fail")
            } catch is PubkyCompanionClaimError {}
        }

        XCTAssertNotNil(try shop.answer(for: shopTestAuthUrl()))
        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing])
        XCTAssertEqual(manager.accounts.map(\.isTrackingEnabled), [true])
    }

    @MainActor
    func testNewLinkOfTheShopGoesOnWithItsUnfinishedAccount() async throws {
        let manager = makeManager()
        for outcome in [AppApprovalOutcome.dropped, .unconfirmed, .pending] {
            try await FakeShopApproval(manager: manager, outcome: .success(outcome)).connect(shopTestAuthUrl())
            XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing])
        }

        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(secret: otherSecret))

        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    @MainActor
    func testApprovalThatCompletesLaterFinishesTheSetupOfItsOwnShop() async throws {
        let manager = makeManager()
        for shop: UInt8 in [7, 8] {
            try await FakeShopApproval(manager: manager, outcome: .success(.pending)).connect(shopTestAuthUrl(shop: shop))
        }
        try await FakeShopApproval(manager: manager, secretKeyHex: otherSellerSecretKeyHex, outcome: .success(.pending))
            .connect(shopTestAuthUrl(secret: otherSecret))
        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing, .authorizing, .authorizing])

        let host = FakeAppHost()
        host.resumed = [
            ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: .completed),
            ResumedAppApproval(appId: Data(repeating: 8, count: 16), outcome: .pending),
        ]
        var approval = host.approval(secretKeyHex: shopTestSecretKeyHex)
        approval.onResumed = { try await manager.finishSetup(shop: $0, exceptFor: $1) }
        await approval.resume()

        XCTAssertEqual(manager.accounts.map(\.setupState), [.active, .authorizing, .authorizing])
    }

    /// An earlier approval of the shop can end while a new link is on its way.
    @MainActor
    func testAnEarlierApprovalThatEndsWaitsForTheNewOnesCall() async throws {
        for isDelivering in [true, false] {
            let manager = makeManager()
            var resuming: Task<[ResumedAppApproval], Never>?
            var whileDelivering: () async -> Void = {}
            let shop = FakeShopApproval(manager: manager, outcome: .success(.pending)) { _ in await whileDelivering() }
            try await shop.connect(shopTestAuthUrl())
            let resume = { [approval = shop.approval] in
                shop.host.resumed = [ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: .completed)]
                resuming = Task { await approval.resume() }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if isDelivering {
                whileDelivering = resume
            } else {
                shop.host.onApprove = resume
            }

            let outcome = try await shop.connect(shopTestAuthUrl(secret: otherSecret))

            XCTAssertEqual(outcome, .pending, "The new approval hasn't ended")
            let ended = await resuming?.value
            XCTAssertEqual(ended?.map(\.outcome), [.completed])
            XCTAssertEqual(manager.accounts.map(\.setupState), [.active], "delivering \(isDelivering)")
            Bitkit.WatchOnlyAccountStore.clear(defaults: defaults)
        }
    }

    /// The new link shared an account of its own, since the earlier one had an account that was in use.
    @MainActor
    func testAnEarlierApprovalDoesntFinishTheAccountOfANewerLink() async throws {
        let manager = makeManager()
        var shop = FakeShopApproval(manager: manager)
        try await shop.connect(shopTestAuthUrl())
        let used = try XCTUnwrap(manager.accounts.first?.id)
        shop.outcome = .success(.pending)
        try await shop.connect(shopTestAuthUrl(secret: otherSecret), accountId: used)
        try await shop.connect(shopTestAuthUrl(secret: thirdSecret))
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active, .authorizing])

        let resumes: [([AppApprovalOutcome], Bitkit.WatchOnlyAccountSetupState)] = [
            ([.completed, .pending], .authorizing), ([.completed], .active),
        ]
        for (named, state) in resumes {
            shop.host.resumed = named.map { ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: $0) }
            await shop.approval.resume()
            XCTAssertEqual(manager.accounts.map(\.setupState), [.active, state])
        }
    }

    /// After a lock the sheet starts again while its first call still goes on.
    @MainActor
    func testASecondCallForALinkRingApprovedEndsAsTheFirst() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        var second: Task<AppApprovalOutcome?, Error>?
        var sent = 0
        var connectAgain: () async throws -> AppApprovalOutcome? = { nil }
        let shop = makeShop(manager, ring) { _ in
            sent += 1
            let connect = connectAgain
            second = Task { @MainActor in try await connect() }
            try await Task.sleep(for: .milliseconds(100))
        }
        connectAgain = { try await shop.connect(shopTestAuthUrl()) }
        _ = try await shop.connect(shopTestAuthUrl())
        _ = try shop.ring.receive(ring.returnLink("x-success"))

        let outcome = try await shop.connect(shopTestAuthUrl())
        let again = try await second?.value

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(again, .completed)
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(ring.opened.count, 1, "Ring isn't asked again")
        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    /// The first call can end while the second one still waits for the wallet.
    @MainActor
    func testACallThatWaitsWhileAnotherUsesUpRingsApprovalDoesntAskRingAgain() async throws {
        let (manager, ring) = (makeManager(), FakeRing())
        var sent = 0
        let shop = makeShop(manager, ring) { _ in sent += 1 }
        _ = try await shop.connect(shopTestAuthUrl())
        _ = try shop.ring.receive(ring.returnLink("x-success"))
        let (reached, atWallet) = AsyncStream<Void>.makeStream()
        let (firstEnded, endFirst) = AsyncStream<Void>.makeStream()
        var waiting = shop
        waiting.beforeWallet = {
            atWallet.finish()
            for await _ in firstEnded {}
        }

        let second = Task { [waiting] in try await waiting.connect(shopTestAuthUrl()) }
        for await _ in reached {}
        let outcome = try await shop.connect(shopTestAuthUrl())
        endFirst.finish()
        let again = try await second.value

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(again, .completed)
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(ring.opened.count, 1, "Ring isn't asked again")
    }

    /// The shop may have the new link's account, but nobody approved the shop with it.
    @MainActor
    func testAnEarlierApprovalFinishesNoSetupOfANewLinkThatFailed() async throws {
        let manager = makeManager()
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl())
        let account = try XCTUnwrap(manager.accounts.first)
        var shop = FakeShopApproval(manager: manager, outcome: .success(.pending))
        await shop.approval.resume()
        try await shop.connect(shopTestAuthUrl(), accountId: account.id)
        shop.host.resumed = [ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: .completed)]
        shop.outcome = .failure(WalletError.Storage(failure: .Full))

        do {
            try await shop.connect(shopTestAuthUrl(secret: otherSecret))
            XCTFail("Expected the new approval to fail")
        } catch WalletError.Storage(failure: .Full) {}

        XCTAssertEqual(manager.accounts.map(\.setupState), [.active, .authorizing])
    }

    /// Neither the approval nor the resume after it could be saved, so only the next resume tells of both.
    @MainActor
    func testAnApprovalPaykitMayHaveKeptIsTheNewestForTheAccounts() async throws {
        let manager = makeManager()
        var shop = FakeShopApproval(manager: manager)
        await shop.approval.resume()
        try await shop.connect(shopTestAuthUrl())
        let used = try XCTUnwrap(manager.accounts.first?.id)
        shop.outcome = .success(.pending)
        try await shop.connect(shopTestAuthUrl(secret: otherSecret), accountId: used)
        shop.outcome = .failure(WalletError.Storage(failure: .Full))
        shop.host.resumeErrors = [WalletError.Storage(failure: .Full)]
        do {
            try await shop.connect(shopTestAuthUrl(secret: thirdSecret))
            XCTFail("Expected the new approval to fail")
        } catch WalletError.Storage(failure: .Full) {}

        for (named, state) in [
            ([AppApprovalOutcome.completed, .pending], Bitkit.WatchOnlyAccountSetupState.authorizing), ([.completed], .active),
        ] {
            shop.host.resumed = named.map { ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: $0) }
            await shop.approval.resume()
            XCTAssertEqual(manager.accounts.map(\.setupState), [.active, state])
        }
    }

    /// However the new link's call and the resumes after it went, nobody approved the shop with its account.
    @MainActor
    func testAnEarlierApprovalThatEndsLaterFinishesNoSetupOfANewLinkThatFailed() async throws {
        let full = WalletError.Storage(failure: .Full)
        let cases: [(error: WalletError, resumeErrors: [WalletError], resumes: [[AppApprovalOutcome]])] = [
            (full, [full], [[.completed]]),
            (full, [full], [[.pending], [.completed]]),
            (full, [], [[.pending], [.completed]]),
            (.ApprovalRefused, [], [[.completed]]),
        ]
        for (index, (error, resumeErrors, resumes)) in cases.enumerated() {
            let manager = makeManager()
            var shop = FakeShopApproval(manager: manager)
            await shop.approval.resume()
            try await shop.connect(shopTestAuthUrl())
            let used = try XCTUnwrap(manager.accounts.first?.id)
            shop.outcome = .success(.pending)
            try await shop.connect(shopTestAuthUrl(secret: otherSecret), accountId: used)
            shop.outcome = .failure(error)
            shop.host.resumeErrors = resumeErrors
            shop.host.resumed = resumes[0].map { ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: $0) }
            _ = try? await shop.connect(shopTestAuthUrl(secret: thirdSecret))

            for named in resumes {
                shop.host.resumed = named.map { ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: $0) }
                await shop.approval.resume()
                XCTAssertEqual(manager.accounts.map(\.setupState), [.active, .authorizing], "case \(index) \(named)")
            }
            Bitkit.WatchOnlyAccountStore.clear(defaults: defaults)
        }
    }

    /// The shop may have the new link's account, but was never approved with it.
    @MainActor
    func testAnEarlierApprovalFinishesNoSetupOfAnAccountThatMayNotHaveArrived() async throws {
        let manager = makeManager()
        var isOnline = true
        var shop = FakeShopApproval(manager: manager) { _ in
            if !isOnline {
                throw URLError(.timedOut)
            }
        }
        try await shop.connect(shopTestAuthUrl())
        let used = try XCTUnwrap(manager.accounts.first?.id)
        shop.outcome = .success(.pending)
        try await shop.connect(shopTestAuthUrl(secret: otherSecret), accountId: used)
        isOnline = false
        _ = try? await shop.connect(shopTestAuthUrl(secret: thirdSecret))
        shop.host.resumed = [ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: .completed)]

        await shop.approval.resume()

        XCTAssertEqual(manager.accounts.map(\.setupState), [.active, .authorizing])
    }

    /// With the newest approval over, those Paykit names are an earlier one's, and the new link's only if there is one more.
    @MainActor
    func testAnApprovalPaykitMayHaveKeptFinishesItsSetupOnlyOnceItIsSure() async throws {
        let cases: [(resumes: [[AppApprovalOutcome]], state: Bitkit.WatchOnlyAccountSetupState)] = [
            ([[.completed]], .authorizing),
            ([[.completed, .pending]], .authorizing),
            ([[.pending, .pending], [.completed, .pending]], .authorizing),
            ([[.pending, .pending], [.completed, .pending], [.completed]], .active),
        ]
        for (resumes, state) in cases {
            let manager = makeManager()
            var shop = FakeShopApproval(manager: manager)
            await shop.approval.resume()
            try await shop.connect(shopTestAuthUrl())
            let used = try XCTUnwrap(manager.accounts.first?.id)
            for (secret, outcome) in [(otherSecret, AppApprovalOutcome.pending), (thirdSecret, .completed)] {
                shop.outcome = .success(outcome)
                try await shop.connect(shopTestAuthUrl(secret: secret), accountId: used)
            }
            shop.outcome = .failure(WalletError.Storage(failure: .Full))
            shop.host.resumeErrors = [WalletError.Storage(failure: .Full)]
            _ = try? await shop.connect(shopTestAuthUrl(secret: fourthSecret))

            for named in resumes {
                shop.host.resumed = named.map { ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: $0) }
                await shop.approval.resume()
            }

            XCTAssertEqual(manager.accounts.map(\.setupState), [.active, state], "\(resumes)")
            Bitkit.WatchOnlyAccountStore.clear(defaults: defaults)
        }
    }

    /// The earlier approval ends in the resume after the failed second try, which says nothing about the link's own account.
    @MainActor
    func testAnEarlierApprovalFinishesNoSetupOfALinkThatIsTriedAgain() async throws {
        for (named, expected) in [
            ([AppApprovalOutcome.completed, .pending], AppApprovalOutcome.pending), ([.completed], nil),
        ] {
            let manager = makeManager()
            var shop = FakeShopApproval(manager: manager)
            await shop.approval.resume()
            try await shop.connect(shopTestAuthUrl())
            let used = try XCTUnwrap(manager.accounts.first?.id)
            shop.outcome = .success(.pending)
            try await shop.connect(shopTestAuthUrl(secret: otherSecret), accountId: used)
            try await shop.connect(shopTestAuthUrl(secret: thirdSecret))
            shop.outcome = .failure(WalletError.Storage(failure: .Full))
            shop.host.resumed = named.map { ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: $0) }

            let outcome = try? await shop.connect(shopTestAuthUrl(secret: thirdSecret))

            XCTAssertEqual(outcome, expected)
            XCTAssertEqual(manager.accounts.map(\.setupState), [.active, .authorizing], "\(named)")
            Bitkit.WatchOnlyAccountStore.clear(defaults: defaults)
        }
    }

    /// The account waits for the link that took it over, not for the one it was set up for.
    @MainActor
    func testAnAccountOfALinkThatFailedWaitsForTheNextLinksApproval() async throws {
        let manager = makeManager()
        var shop = FakeShopApproval(manager: manager)
        try await shop.connect(shopTestAuthUrl())
        let used = try XCTUnwrap(manager.accounts.first?.id)
        shop.outcome = .success(.pending)
        try await shop.connect(shopTestAuthUrl(secret: otherSecret), accountId: used)
        shop.outcome = .failure(WalletError.ApprovalRefused)
        _ = try? await shop.connect(shopTestAuthUrl(secret: thirdSecret))
        shop.outcome = .success(.pending)
        try await shop.connect(shopTestAuthUrl(secret: fourthSecret))

        for (named, state) in [
            ([AppApprovalOutcome.completed, .pending], Bitkit.WatchOnlyAccountSetupState.authorizing), ([.completed], .active),
        ] {
            shop.host.resumed = named.map { ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: $0) }
            await shop.approval.resume()
            XCTAssertEqual(manager.accounts.map(\.setupState), [.active, state])
        }
    }

    /// Paykit names an approval that completed only once, whatever comes of the call that learns it.
    @MainActor
    func testAnEarlierApprovalLeavesNoAccountAuthorizingWhenTheNewOneFails() async throws {
        let manager = makeManager()
        var shop = FakeShopApproval(manager: manager, outcome: .success(.pending))
        try await shop.connect(shopTestAuthUrl())
        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing])
        shop.host.resumed = [ResumedAppApproval(appId: Data(repeating: 7, count: 16), outcome: .completed)]
        shop.outcome = .failure(WalletError.Storage(failure: .Full))

        do {
            try await shop.connect(shopTestAuthUrl(secret: otherSecret))
            XCTFail("Expected the new approval to fail")
        } catch WalletError.Storage(failure: .Full) {}

        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    @MainActor
    func testAnApprovalFinishesNoSetupOfAnotherBitcoinWallet() async throws {
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = makeManager(node)
        try await FakeShopApproval(manager: manager, outcome: .success(.pending)).connect(shopTestAuthUrl())

        node.currentWalletIndex = 1
        try await manager.finishSetup(shop: shopTestOwner())

        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing])
    }

    // MARK: - An account per shop

    @MainActor
    func testReconnectingShopFindsItsAccount() async throws {
        let manager = makeManager()
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(shop: 8))
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl())

        let account = try XCTUnwrap(manager.reusableAccount(of: shopTestOwner()))
        XCTAssertEqual(account.id, manager.accounts.last?.id)
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(secret: otherSecret), accountId: account.id)

        XCTAssertEqual(manager.accounts.count, 2)
        XCTAssertEqual(try manager.reusableAccount(of: shopTestOwner())?.id, account.id)
    }

    @MainActor
    func testShopFindsItsAccountAfterAWalletRestore() async throws {
        let manager = makeManager()
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl())
        let account = try XCTUnwrap(manager.accounts.first)
        let snapshot = try Bitkit.WatchOnlyAccountStore.backupSnapshot(defaults: defaults)

        let backup = try JSONEncoder().encode(WalletBackupV1(
            version: 1, createdAt: 1, transfers: [], watchOnlyAccounts: snapshot.accounts,
            watchOnlyAccountAllocationState: snapshot.allocationState
        ))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: backup) as? [String: Any])
        let saved = try XCTUnwrap((json["watchOnlyAccounts"] as? [[String: Any]])?.first)
        XCTAssertEqual(saved["appId"] as? String, "07070707070707070707070707070707")
        XCTAssertEqual((saved["sellerPubky"] as? String)?.count, 52)

        try await manager.clear()
        XCTAssertNil(try manager.reusableAccount(of: shopTestOwner()), "A new wallet knows no shop")

        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: backup)
        try await manager.restore(payload.watchOnlyAccounts, allocationState: payload.watchOnlyAccountAllocationState)
        XCTAssertEqual(manager.accounts, [account])
        XCTAssertEqual(try manager.reusableAccount(of: shopTestOwner())?.id, account.id)
    }

    /// A 3.2 backup, whose accounts name no shop.
    @MainActor
    func testWalletBackupWithoutTheShopFieldsLoads() async throws {
        let xpub = try await ApprovalFakeWatchOnlyAccountNode().exportWatchOnlyAccountXpub(accountIndex: 3, addressType: .nativeSegwit)
        let backup = """
        {"version":1,"createdAt":1,"transfers":[],"watchOnlyAccounts":[{
            "id":"5D7E2D2C-8B0B-4B7B-9C55-0E3B0C1D2E3F","walletIndex":0,"accountIndex":3,"addressType":"nativeSegwit",
            "xpub":"\(xpub)","requestFingerprint":"request","createdAt":1000,"name":"Creator store",
            "isTrackingEnabled":true,"setupState":"active"}]}
        """
        let manager = makeManager()

        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: Data(backup.utf8))
        try await manager.restore(payload.watchOnlyAccounts, allocationState: payload.watchOnlyAccountAllocationState)

        let account = try XCTUnwrap(manager.reusableAccounts.first)
        XCTAssertEqual(account.name, "Creator store")
        XCTAssertNil(account.appId)
        XCTAssertNil(account.sellerPubky)

        // Picked by hand once, the shop finds it from then on.
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(), accountId: account.id)
        XCTAssertEqual(try manager.reusableAccount(of: shopTestOwner())?.id, account.id)
    }

    @MainActor
    func testTwoSellersOfOneShopHaveTheirOwnAccounts() async throws {
        let manager = makeManager()
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl())
        try await FakeShopApproval(manager: manager, secretKeyHex: otherSellerSecretKeyHex).connect(shopTestAuthUrl(secret: otherSecret))

        let owners = try [shopTestOwner(), shopTestOwner(secretKeyHex: otherSellerSecretKeyHex)]
        XCTAssertNotEqual(owners.first, owners.last)
        XCTAssertEqual(manager.accounts.map(\.shop), owners)
    }

    @MainActor
    func testShopMovedToAnotherAccountLeavesTheOneItHad() async throws {
        let manager = makeManager()
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl())
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(shop: 8))
        let other = try XCTUnwrap(manager.accounts.last)

        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(secret: otherSecret), accountId: other.id)

        XCTAssertEqual(manager.accounts.map(\.shop), try [nil, shopTestOwner()])
        XCTAssertEqual(try Bitkit.WatchOnlyAccountStore.load(defaults: defaults), manager.accounts)
    }

    /// The seller picks the account of shop 7 for shop 8, which has one of its own.
    @MainActor
    func testAFailedDeliveryLeavesTheAccountsWithTheirShops() async throws {
        let manager = makeManager()
        for shop: UInt8 in [7, 8] {
            try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(shop: shop))
        }
        let accounts = manager.accounts
        XCTAssertEqual(accounts.map(\.shop), try [shopTestOwner(), shopTestOwner(shop: 8)])
        var isRelayDown = true
        let shop = FakeShopApproval(manager: manager) { [defaults] _ in
            let saved = try Bitkit.WatchOnlyAccountStore.load(defaults: defaults)
            XCTAssertEqual(saved.map(\.shop), try [shopTestOwner(shop: 8), nil], "Saved before the shop can have the account")
            if isRelayDown {
                throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
            }
        }
        let url = shopTestAuthUrl(secret: otherSecret, shop: 8)

        await assertDeliveryFails { try await shop.connect(url, accountId: accounts.first?.id) }
        XCTAssertEqual(manager.accounts, accounts)
        XCTAssertEqual(try Bitkit.WatchOnlyAccountStore.load(defaults: defaults), accounts)

        isRelayDown = false
        try await shop.connect(url)
        XCTAssertEqual(manager.accounts.map(\.shop), try [shopTestOwner(shop: 8), nil])
    }

    @MainActor
    func testACanceledDeliveryLeavesTheAccountsWithTheirShops() async throws {
        let manager = makeManager()
        for shop: UInt8 in [7, 8] {
            try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(shop: shop))
        }
        let accounts = manager.accounts
        let shop = FakeShopApproval(manager: manager) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            try Task.checkCancellation()
        }

        let result = await Task {
            try await shop.connect(shopTestAuthUrl(secret: otherSecret, shop: 8), accountId: accounts.first?.id)
        }.result

        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(manager.accounts, accounts)
        XCTAssertEqual(try Bitkit.WatchOnlyAccountStore.load(defaults: defaults), accounts)
    }

    /// The shop may have it, so its next link goes on with it.
    @MainActor
    func testANewAccountKeepsItsShopAfterAFailedDelivery() async throws {
        let manager = makeManager()
        let shop = FakeShopApproval(manager: manager) { _ in throw PubkyCompanionClaimError.RelayDeliveryFailure(reason: "") }

        await assertDeliveryFails { try await shop.connect(shopTestAuthUrl()) }
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl(secret: otherSecret))

        XCTAssertEqual(manager.accounts.map(\.setupState), [.active])
    }

    /// The seller asked for a new account, so the next link offers both again.
    @MainActor
    func testANewAccountThatWasNeverSentDoesNotTakeTheNextLink() async throws {
        let manager = makeManager()
        try await FakeShopApproval(manager: manager).connect(shopTestAuthUrl())
        let account = try XCTUnwrap(manager.accounts.first)
        let shop = FakeShopApproval(manager: manager) { _ in throw PubkyCompanionClaimError.InvalidClaim(reason: "") }

        _ = try? await shop.connect(shopTestAuthUrl(secret: otherSecret))

        XCTAssertEqual(manager.accounts.map(\.setupState), [.active, .pendingDelivery])
        XCTAssertNil(try manager.unfinishedAccount(authUrl: shopTestAuthUrl(), shop: shopTestOwner()))
        XCTAssertEqual(try manager.reusableAccount(of: shopTestOwner()), account)
    }

    private let otherSecret = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private let thirdSecret = "BAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private let fourthSecret = "CAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    private let otherSellerSecretKeyHex = String(repeating: "22", count: 32)

    @MainActor
    private func assertDeliveryFails(_ body: () async throws -> AppApprovalOutcome?, line: UInt = #line) async {
        do {
            let outcome = try await body()
            XCTFail("Expected the delivery to fail, got \(String(describing: outcome))", line: line)
        } catch PubkyCompanionClaimError.RelayDeliveryFailure {
        } catch {
            XCTFail("Unexpected error \(error)", line: line)
        }
    }

    @MainActor
    private func assertThrows<E: Error & Equatable>(
        _ expected: E, _ body: () async throws -> AppApprovalOutcome?, line: UInt = #line
    ) async {
        do {
            let outcome = try await body()
            XCTFail("Expected \(expected), got \(String(describing: outcome))", line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, line: line)
        }
    }
}

// MARK: - Test shops

/// An HTTP relay on this device that gives every request the same answer.
private final class LoopbackRelay: @unchecked Sendable {
    private let listener: NWListener
    private let answer: String
    private let received = OSAllocatedUnfairLock(initialState: [(line: String, body: Data)]())

    var requests: [(line: String, body: Data)] {
        received.withLock { $0 }
    }

    init(answer: String) async throws {
        self.answer = answer
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.read(connection, after: Data())
        }
        await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready, .failed:
                    listener?.stateUpdateHandler = nil
                    continuation.resume()
                default: break
                }
            }
            listener.start(queue: .global())
        }
    }

    deinit {
        listener.cancel()
    }

    func link(_ claim: PubkyAuthClaim) -> String {
        shopTestAuthUrl(claim: claim)
            .replacingOccurrences(of: "https://httprelay.pubky.app", with: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)")
    }

    private func read(_ connection: NWConnection, after earlier: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, isComplete, error in
            let bytes = earlier + (data ?? Data())
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                return isComplete || error != nil ? connection.cancel() : read(connection, after: bytes)
            }
            let lines = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let length = lines.lazy.map { $0.lowercased() }.first { $0.hasPrefix("content-length: ") }.flatMap { Int($0.dropFirst(16)) } ?? 0
            let body = Data(bytes[end.upperBound...])
            guard body.count >= length || isComplete || error != nil else { return read(connection, after: bytes) }
            received.withLock { $0.append((lines[0], body)) }
            let response = Data("HTTP/1.1 \(answer)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

let shopTestSecretKeyHex = String(repeating: "11", count: 32)

/// A shop's sign-in link; `shop` tells its app, and the app record its grant is for, from the others.
func shopTestAuthUrl(
    secret: String = "e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s", claim: PubkyAuthClaim? = .watchOnlyAccountV1, shop: UInt8 = 7
) -> String {
    "pubkyauth://signin_grant?caps=/pub/pubky-dispatch/v1/apps/yyyyyyyyyyyyyyyyyyyyyyyyy\(shop).json:rw" +
        "&relay=https://httprelay.pubky.app/inbox/&secret=\(secret)" +
        "&cid=shop.test&cpk=5jsjx1o6fzu6aeeo697r3i5rx15zq41kikcye8wtwdqm4nb4tryo" +
        "&x-pubky-dispatch-claim=pubky-dispatch.v1.approval&x-pubky-dispatch-request=\(shop)" +
        (claim.map { "&\(PubkyAuthClaim.queryParameter)=\($0.rawValue)" } ?? "")
}

func parseShopTestUrl(_ url: String, requestHash: Data? = nil) throws -> PubkyAuthRequest {
    try PubkyAuthRequest.parse(url: url) { link in
        let shop = URLComponents(string: link)?.queryItems?.first { $0.name == "x-pubky-dispatch-request" }?.value.flatMap { UInt8($0) }
        return try AppRequestView(
            appId: Data(repeating: XCTUnwrap(shop), count: 16), clientId: "shop.test",
            scopes: [.requestLabel(label: "shop-1"), .settlements, .contacts], expectedSigner: nil,
            requestHash: requestHash ?? Data(SHA256.hash(data: Data(link.utf8)))
        )
    }
}

func shopTestOwner(secretKeyHex: String = shopTestSecretKeyHex, shop: UInt8 = 7) throws -> Bitkit.WatchOnlyAccountShop {
    try PaykitShopConnection.Seller(secretKeyHex: secretKeyHex).shop(appId: Data(repeating: shop, count: 16))
}

/// Connects shops as the sheet does, with the relay and Paykit replaced. A new one remembers no answers, like a restarted app.
@MainActor
struct FakeShopApproval {
    /// What reached the relay.
    struct Message {
        let claim: PubkyAuthClaim
        let bytes: Data

        var account: Data {
            bytes.dropFirst().prefix(84)
        }

        /// What follows the version, the account, its signature and the certificate.
        var usdtAddress: Data? {
            let rest = bytes.dropFirst(1 + 84 + 64 + FakeShopApproval.certificate.count)
            return rest.isEmpty ? nil : rest.prefix(20)
        }
    }

    nonisolated static let certificate = Data(repeating: 0xCE, count: 668)

    let manager: Bitkit.WatchOnlyAccountManager
    /// Nil when Bitkit can't read the key of the pubky, as when Pubky Ring no longer shares it.
    let secretKeyHex: String?
    let usdtAddress: String?
    var outcome: Result<AppApprovalOutcome, Error>
    var requestHash: Data?
    /// The address the wallet gives while approving; the reviewed one unless a test changes it.
    var currentUsdtAddress: () async throws -> String
    var isUsdtEnabled: () -> Bool = { true }
    var sign: @MainActor (_ label: String, _ fields: [Data]) -> Data = { Data(SHA512.hash(data: signedBytes($0, $1))) }
    /// Runs before each look for the open wallet.
    var beforeWallet: @Sendable () async -> Void = {}
    let host = FakeAppHost()
    static let recordsSuite = "FakeShopApproval"
    let records = PaykitAppRecords(defaults: UserDefaults(suiteName: recordsSuite) ?? .standard)
    /// Asked for no pubky unless a test links this one from Pubky Ring.
    let ring: PaykitRingShopApproval
    let visit = PaykitOpenAttempt()
    private let deliver: @MainActor (Message) async throws -> Void

    init(
        manager: Bitkit.WatchOnlyAccountManager, secretKeyHex: String? = shopTestSecretKeyHex, usdtAddress: String? = nil,
        outcome: Result<AppApprovalOutcome, Error> = .success(.completed), ring: FakeRing? = nil,
        deliver: @escaping @MainActor (Message) async throws -> Void = { _ in }
    ) {
        self.manager = manager
        self.secretKeyHex = secretKeyHex
        self.usdtAddress = usdtAddress
        self.outcome = outcome
        self.deliver = deliver
        self.ring = ring?.approval() ?? PaykitRingShopApproval(calls: .init(isLinked: { _ in false }, load: { nil }))
        currentUsdtAddress = { try XCTUnwrap(usdtAddress) }
    }

    private var connection: PaykitShopConnection {
        host.sign = { [sign] label, fields in await SignedStatement(signature: sign(label, fields), certificate: Self.certificate) }
        return PaykitShopConnection(
            accountManager: manager, approval: approval, records: records,
            ring: ring, visit: visit,
            deliver: { [deliver] _, claim, message in try await deliver(Message(claim: claim, bytes: message)) }
        )
    }

    var approval: PaykitAppApproval {
        var approval = host.approval(secretKeyHex: secretKeyHex)
        approval.onResumed = { [manager] in try await manager.finishSetup(shop: $0, exceptFor: $1) }
        approval.wallet = { [wallet = approval.wallet, beforeWallet] in
            await beforeWallet()
            return await wallet()
        }
        return approval
    }

    @discardableResult
    func connect(_ url: String, accountId: UUID? = nil, hasChoice: Bool = true) async throws -> AppApprovalOutcome? {
        host.answers = [outcome]
        let choice = PaykitShopConnection.Choice(accountName: "paykit account", accountId: accountId, usdtAddress: usdtAddress)
        return try await connection.connect(
            parseShopTestUrl(url, requestHash: requestHash), shownPublicKey: FakeAppHost.publicKey(secretKeyHex),
            choice: ring.approvedChoice(for: url) ?? (hasChoice ? choice : nil),
            usdtAddress: currentUsdtAddress, isUsdtEnabled: isUsdtEnabled
        )
    }

    func answer(for url: String) throws -> PaykitShopAnswer? {
        try connection.answer(for: parseShopTestUrl(url, requestHash: requestHash), in: host.wallet)
    }

    /// What a statement's signature covers: the label and each field, each after its length.
    nonisolated static func signedBytes(_ label: String, _ fields: [Data]) -> Data {
        ([Data(label.utf8)] + fields).reduce(into: Data()) { bytes, field in
            bytes += withUnsafeBytes(of: UInt32(field.count).bigEndian) { Data($0) } + field
        }
    }
}
