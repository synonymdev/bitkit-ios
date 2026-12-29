@testable import Bitkit
import struct BitkitCore.PubkyGrantSession
import Foundation
import os
import Paykit
import XCTest

final class PaykitPublicEndpointsTests: XCTestCase {
    private let address = "bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080"
    private static let otherAddress = "bcrt1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3qzf4jry"
    fileprivate static let usdtAddress = "0x7a3f09c51d2e4b86a0c3e5f7d9b1a2c4e6f80913"
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suite = "PaykitPublicEndpointsTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testPublishesTheEndpointsOnceAndAgainOnlyWhenSomethingChanged() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()

        await endpoints.afterReceive(wallet)
        await endpoints.afterReceive(wallet)
        var sets = await wallet.sets
        XCTAssertEqual(sets, [[
            PublicEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"),
            PublicEndpoint(identifier: PaykitBitcoin.onchainIdentifier(address: address) ?? "", payload: address),
        ]])

        let unrelated = await endpoints.paymentReceived(paymentHash: "other")
        XCTAssertFalse(unrelated, "Another payment leaves the published invoice")
        let paid = await endpoints.paymentReceived(paymentHash: "HASH1")
        XCTAssertTrue(paid, "Payment hashes match whatever their case")
        await endpoints.afterReceive(wallet)
        sets = await wallet.sets
        XCTAssertEqual(sets.last?.first?.payload, "lnbcrt2", "A paid invoice is replaced")
        XCTAssertEqual(sets.count, 2)
    }

    @MainActor
    func testAPubkyPublishesFromTheSaveOfItsProfileUntilTheProfileIsGone() async throws {
        let keys = ["name", "image_uri", "owner", "setup_pending"].map { "pubky_profile_\($0)" }
        let previous = keys.map { UserDefaults.standard.object(forKey: $0) }
        TeardownSeams.stub()
        defer {
            TeardownSeams.restore()
            zip(keys, previous).forEach { UserDefaults.standard.set($1, forKey: $0) }
        }
        var sources = FakeSources(address: address).sources
        sources.isPublishing = { PaykitPublicEndpoints.isPublishing(isEnabled: true) }
        let endpoints = PaykitPublicEndpoints(sources: sources, defaults: defaults)
        let wallet = FakePublicWallet()
        let manager = PubkyProfileManager(
            remoteProfileResolver: { _ in throw PubkyServiceError.profileNotFound },
            profilePublisher: { _, _ in }
        )

        try await manager.completeSignupAuthenticationForTesting(
            publicKey: "pubky_test",
            registerIdentity: {
                PubkyRegisteredIdentity(
                    session: PubkyGrantSession(
                        sessionSecret: "session", publicKey: "pubky_test", clientId: "", capabilities: ""
                    ),
                    secretKeyHex: "secret-key", teardownEpoch: 0
                )
            },
            approveAuth: {},
            activateIdentity: { _ in }
        )
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertEqual(own, [], "A sign-up that stopped at the profile form")

        try await manager.saveProfileForTesting(name: "Alice", bio: "", links: [], tags: [])
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own.count, 2, "The first read after Save")

        await manager.loadProfile()
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own, [], "A profile deleted on pubky.app")
    }

    func testTurningUsdtOffOrOnChangesTheNextPublishedEndpoints() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        let usdt = PublicEndpoint(identifier: PaykitUsdt.identifier, payload: Self.usdtAddress)

        source.usdt.withLock { $0 = true }
        await endpoints.sync(wallet)
        var sets = await wallet.sets
        XCTAssertEqual(sets.last?.contains(usdt), true)

        // The toggle only syncs; the setting is read when the sync runs.
        source.usdt.withLock { $0 = false }
        await endpoints.sync(wallet)
        sets = await wallet.sets
        XCTAssertEqual(sets.last?.contains(usdt), false, "Turning USDT off leaves it out of the next published set")
        XCTAssertEqual(sets.last?.count, 2, "The Bitcoin endpoints stay")

        source.usdt.withLock { $0 = true }
        await endpoints.sync(wallet)
        sets = await wallet.sets
        XCTAssertEqual(sets.last?.contains(usdt), true, "Turning it on adds it again")
    }

    func testAnInvoicePaidWhileTheAppWasClosedIsReplacedAtTheNextStart() async {
        let source = FakeSources(address: address)
        let wallet = FakePublicWallet()
        await PaykitPublicEndpoints(sources: source.sources, defaults: defaults).afterReceive(wallet)

        // Paid while the app was closed, so no `paymentReceived` came; the next launch's endpoints start afresh.
        source.paidHashes.withLock { _ = $0.insert("hash1") }
        await PaykitPublicEndpoints(sources: source.sources, defaults: defaults).afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1", "lnbcrt2"])
    }

    func testAnInvoicePaidWhileTheWalletWasClosedIsReplacedWhenItsFeedResumes() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        source.paidHashes.withLock { _ = $0.insert("hash1") }
        await endpoints.resume(PaykitOpenAttempt())
        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1", "lnbcrt2"])
    }

    func testAnInvoiceWhosePaymentCantBeReadYetStaysPublishedAndIsCheckedAgain() async {
        let source = FakeSources(address: address)
        let wallet = FakePublicWallet()
        await PaykitPublicEndpoints(sources: source.sources, defaults: defaults).afterReceive(wallet)
        source.paidHashes.withLock { _ = $0.insert("hash1") }
        source.paidReadFails.withLock { $0 = true }
        source.invoiceFails.withLock { $0 = true }

        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        await endpoints.afterReceive(wallet)
        var sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1"], "The Lightning endpoint stays published")

        source.paidReadFails.withLock { $0 = false }
        source.invoiceFails.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1", "lnbcrt2"], "The next receive finds it paid")
    }

    func testARailReadyAgainKeepsAnInvoiceAlreadyOnItOrOneTheChannelsStillTake() async throws {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        func keep(_ invoice: PaykitPublicEndpoints.StoredInvoice) throws {
            try defaults.set(JSONEncoder().encode(invoice), forKey: PaykitPublicEndpoints.invoiceKey)
        }

        try keep(.init(bolt11: "lnbcrt1", paymentHash: "hash1", expiresAt: 2_000_000, isRail: true))
        var syncs = await endpoints.invoiceNeedsRail(goesToRail: true)
        XCTAssertFalse(syncs, "A launch that finds the rail ready again keeps the invoice on it")

        try keep(.init(bolt11: "lnbcrt1", paymentHash: "hash1", expiresAt: 2_000_000, isRail: false))
        syncs = await endpoints.invoiceNeedsRail(goesToRail: false)
        XCTAssertFalse(syncs, "The channels still take the endpoint")
        syncs = await endpoints.invoiceNeedsRail(goesToRail: nil)
        XCTAssertFalse(syncs, "Before the node runs nothing is judged")
        syncs = await endpoints.invoiceNeedsRail(goesToRail: true)
        XCTAssertTrue(syncs)
        XCTAssertNotNil(defaults.data(forKey: PaykitPublicEndpoints.invoiceKey), "Kept until its replacement exists")
    }

    func testAnInvoiceKeptForAnotherPubkyIsNeverPublished() async throws {
        let source = FakeSources(address: address)
        let other = PaykitPublicEndpoints.StoredInvoice(
            bolt11: "lnbcrt0", paymentHash: "hash0", expiresAt: 2_000_000, identity: "pubky\(String(repeating: "b", count: 52))"
        )
        try defaults.set(JSONEncoder().encode(other), forKey: PaykitPublicEndpoints.invoiceKey)
        let wallet = FakePublicWallet()

        await PaykitPublicEndpoints(sources: source.sources, defaults: defaults).afterReceive(wallet)
        await PaykitPublicEndpoints(sources: source.sources, defaults: defaults).afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1"], "Its own stays for the next launch")
    }

    func testAnInvoiceWhoseChannelsClosedWhileTheAppWasntRunningIsWithdrawn() async {
        let source = FakeSources(address: address)
        source.hintChannels.withLock { $0 = [1] }
        let wallet = FakePublicWallet()
        await PaykitPublicEndpoints(sources: source.sources, defaults: defaults).afterReceive(wallet)
        source.invoiceLacksHints.withLock { $0 = true }

        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        var isForgotten = await endpoints.forgetInvoice(unlessPayableWith: [1, 2])
        XCTAssertFalse(isForgotten)
        isForgotten = await endpoints.forgetInvoice(unlessPayableWith: [2])
        XCTAssertTrue(isForgotten)
        await endpoints.afterReceive(wallet)

        let own = await wallet.own
        XCTAssertEqual(own.map(\.payload), [address])
    }

    func testANodeThatRunsAgainReplacesTheRailInvoiceTheChannelsNowTake() async throws {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        // Issued on the rail while the node was stopped.
        try defaults.set(
            JSONEncoder().encode(PaykitPublicEndpoints.StoredInvoice(bolt11: "lnbcrt0", paymentHash: "hash0", expiresAt: 2_000_000, isRail: true)),
            forKey: PaykitPublicEndpoints.invoiceKey
        )
        let wallet = FakePublicWallet()

        let syncs = await endpoints.invoiceNeedsRail(goesToRail: false)
        await endpoints.afterReceive(wallet)

        XCTAssertTrue(syncs, "The channels take the endpoint now, so the rail's invoice is replaced")
        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1"])
    }

    func testAReplacementThatFindsNoInvoiceKeepsTheValidOneAndTriesAgain() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        // The channels take it now, but their invoice has no route hints yet.
        source.invoiceLacksHints.withLock { $0 = true }

        _ = await endpoints.invoiceNeedsRail(goesToRail: true)
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertEqual(own.first?.payload, "lnbcrt1", "The still-valid invoice stays published")

        source.invoiceLacksHints.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own.first?.payload, "lnbcrt2", "The next receive tries again")
    }

    func testAPaidInvoiceDueForReplacingIsWithdrawnWhileNoneCanBeMade() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        source.paidHashes.withLock { _ = $0.insert("hash1") }
        source.invoiceFails.withLock { $0 = true }

        _ = await endpoints.invoiceNeedsRail(goesToRail: true)
        await endpoints.afterReceive(wallet)

        let own = await wallet.own
        XCTAssertEqual(own.map(\.identifier), [PaykitBitcoin.onchainIdentifier(address: address) ?? ""])
    }

    func testAnInvoiceDueForReplacingStaysPublishedWhileNoneCanBeMade() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        source.invoiceFails.withLock { $0 = true }

        let syncs = await endpoints.invoiceNeedsRail(goesToRail: true)
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertTrue(syncs)
        XCTAssertEqual(own.first?.payload, "lnbcrt1", "The still-valid invoice stays published")

        source.invoiceFails.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own.first?.payload, "lnbcrt2", "Its replacement takes over once it exists")
    }

    func testAnInvoiceMadeBeforeTheNodeRanIsReplacedWhenNoneWasKept() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        // The node finishes starting while the first sync makes the invoice on the rail.
        source.duringInvoice.withLock { $0 = { _ = await endpoints.invoiceNeedsRail(goesToRail: false) } }
        let wallet = FakePublicWallet()

        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt2"], "Only the invoice made after the node ran is published")
    }

    func testAnExpiredInvoiceIsReplacedWhateverSideItIsOn() async throws {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        try defaults.set(
            JSONEncoder().encode(PaykitPublicEndpoints.StoredInvoice(bolt11: "lnbcrt0", paymentHash: "hash0", expiresAt: 999_000, isRail: false)),
            forKey: PaykitPublicEndpoints.invoiceKey
        )

        let wallet = FakePublicWallet()

        let syncs = await endpoints.invoiceNeedsRail(goesToRail: false)
        await endpoints.afterReceive(wallet)

        XCTAssertTrue(syncs)
        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1"])
    }

    func testARailReadyAfterASyncThatMadeNoInvoiceMakesOne() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        // Spark still connecting and no channel hints: the first sync publishes no Lightning endpoint.
        source.invoiceLacksHints.withLock { $0 = true }
        await endpoints.afterReceive(wallet)
        source.invoiceLacksHints.withLock { $0 = false }

        let syncs = await endpoints.invoiceNeedsRail(goesToRail: nil)
        await endpoints.afterReceive(wallet)

        XCTAssertTrue(syncs)
        let sets = await wallet.sets
        XCTAssertEqual(sets.last?.first?.payload, "lnbcrt1")
    }

    func testAnInvoiceNearItsExpiryIsReplaced() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        source.clock.withLock { $0 += 86400 - PaykitPublicEndpoints.invoiceRefreshBufferSecs }
        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1", "lnbcrt2"])
    }

    func testAnInvoiceThatCantBeMadeNowKeepsTheOneStillValidAndIsTriedAgain() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        source.clock.withLock { $0 += 86400 - PaykitPublicEndpoints.invoiceRefreshBufferSecs }
        source.invoiceFails.withLock { $0 = true }
        await endpoints.afterReceive(wallet)
        var sets = await wallet.sets
        XCTAssertEqual(sets.count, 1, "The Lightning endpoint stays published")

        source.invoiceFails.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1", "lnbcrt2"], "The next receive makes it")
    }

    func testTurningUsdtOnAddsItsAddress() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        source.usdt.withLock { $0 = true }
        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.last?.last, PublicEndpoint(identifier: PaykitUsdt.identifier, payload: Self.usdtAddress))
    }

    func testAUsdtAddressThatCantBeReadStaysPublished() async {
        let source = FakeSources(address: address)
        source.usdt.withLock { $0 = true }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        source.usdtFails.withLock { $0 = true }
        await endpoints.paymentReceived(paymentHash: "hash1")
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertEqual(own.map(\.payload), ["lnbcrt2", address, Self.usdtAddress])

        source.usdt.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own.map(\.payload), ["lnbcrt2", address], "Turned off it goes")
    }

    func testUsdtOrPaykitTurnedOffDuringASyncIsNotPublishedByIt() async throws {
        for isUsdt in [true, false] {
            let source = FakeSources(address: address)
            source.usdt.withLock { $0 = true }
            source.duringAddress.withLock {
                $0 = { (isUsdt ? source.usdt : source.publishing).withLock { $0 = false } }
            }
            let wallet = FakePublicWallet()

            try await PaykitPublicEndpoints(sources: source.sources, defaults: makeIsolatedDefaults()).sync(wallet)

            let sets = await wallet.sets
            XCTAssertEqual(sets.map { $0.map(\.payload) }, isUsdt ? [["lnbcrt1", address]] : [])
        }
    }

    func testAnUnreadyUsdtWalletDoesntHoldBackTheBitcoinEndpoints() async {
        let source = FakeSources(address: address)
        source.usdt.withLock { $0 = true }
        source.usdtFails.withLock { $0 = true }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()

        await endpoints.afterReceive(wallet)

        let own = await wallet.own
        XCTAssertEqual(own.map(\.identifier), [PaykitBitcoin.lightningBolt11, PaykitBitcoin.onchainIdentifier(address: address) ?? ""])

        source.usdtFails.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        let retried = await wallet.own
        XCTAssertEqual(retried.last, PublicEndpoint(identifier: PaykitUsdt.identifier, payload: Self.usdtAddress), "A deferred USDT endpoint follows")
    }

    func testAfterAWithdrawalNothingPublishesUntilTheNextFeedResumes() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        await endpoints.withdraw(wallet)
        await endpoints.markStale()
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertEqual(own, [], "The closing wallet's feed publishes nothing again")

        let ended = PaykitOpenAttempt()
        ended.end()
        await endpoints.resume(ended)
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own, [], "A feed whose opening the teardown ended doesn't resume publishing")

        await endpoints.resume(PaykitOpenAttempt())
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertFalse(own.isEmpty, "The next feed publishes again")
    }

    func testASyncInFlightWhenTheWithdrawalStartsPublishesNothing() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.hangOnce()
        let syncing = Task { await endpoints.sync(wallet) }
        while await wallet.ownReads == 0 {
            await Task.yield()
        }

        await endpoints.withdraw(wallet)
        await syncing.value

        let sets = await wallet.sets
        XCTAssertEqual(sets, [[]], "The cancelled sync never published")
    }

    func testASyncQueuedForAWalletWhoseAttemptEndedPublishesNothing() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        let current = PaykitOpenAttempt()
        let closing = PaykitOpenAttempt()
        await wallet.holdNextOwnRead()
        let first = Task { await endpoints.sync(wallet, in: current) }
        while await wallet.ownReads == 0 {
            await Task.yield()
        }
        let second = Task { await endpoints.sync(wallet, in: closing) }
        while await endpoints.queuedStepCount < 2 {
            await Task.yield()
        }

        // A shutdown or wipe ends the attempt of the wallet it closes while that wallet's sync waits its turn.
        closing.end()
        await wallet.releaseOwnRead()
        await first.value
        await second.value

        let reads = await wallet.ownReads
        XCTAssertEqual(reads, 1, "Only the current wallet's sync read the endpoints")
    }

    func testAWithdrawalStopsEverySyncQueuedBehindOneThatIgnoresCancellation() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.holdNextOwnRead()
        let first = Task { await endpoints.sync(wallet) }
        while await wallet.ownReads == 0 {
            await Task.yield()
        }
        let second = Task { await endpoints.sync(wallet) }
        while await endpoints.queuedStepCount < 2 {
            await Task.yield()
        }

        let withdrawal = Task { await endpoints.withdraw(wallet) }
        while defaults.data(forKey: PaykitPublicEndpoints.invoiceKey) != nil {
            await Task.yield()
        }
        await wallet.releaseOwnRead()
        await first.value
        await second.value
        await withdrawal.value

        let sets = await wallet.sets
        let reads = await wallet.ownReads
        XCTAssertEqual(sets, [[]], "Neither sync published once the withdrawal began")
        XCTAssertEqual(reads, 1, "Only the held sync read the endpoints")
    }

    func testAWithdrawalWaitsForTheRunningSyncOfACancelledFeed() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.holdNextOwnRead()
        let syncing = Task { await endpoints.sync(wallet) }
        while await wallet.ownReads == 0 {
            await Task.yield()
        }

        syncing.cancel()
        let withdrawal = Task { await endpoints.withdraw(wallet) }
        while await endpoints.queuedStepCount < 2 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(100))
        var sets = await wallet.sets
        XCTAssertEqual(sets, [], "The withdrawal waits for the sync's Paykit call to return")

        await wallet.releaseOwnRead()
        await syncing.value
        await withdrawal.value
        sets = await wallet.sets
        XCTAssertEqual(sets, [[]], "The withdrawal ran once the sync ended")
    }

    func testAnInvoiceMadeAcrossAChannelChangeIsReplacedBeforeItIsPublished() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        source.duringInvoice.withLock { $0 = { await endpoints.dropInvoice() } }
        let wallet = FakePublicWallet()

        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt2"], "Only the invoice made after the change is published")
        let paid = await endpoints.paymentReceived(paymentHash: "hash2")
        XCTAssertTrue(paid, "The published invoice is the kept one, so its payment is seen")
    }

    func testAnInvoiceDroppedWhileTheAddressIsReadIsNotPublished() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        source.duringAddress.withLock { $0 = { await endpoints.dropInvoice() } }
        let wallet = FakePublicWallet()

        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt2"], "Only the invoice made after the drop is published")
    }

    func testAnInvoiceWithoutHintsMadeAcrossAChannelChangeIsMadeAgain() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        source.invoiceLacksHints.withLock { $0 = true }
        source.duringInvoice.withLock { $0 = {
            source.invoiceLacksHints.withLock { $0 = false }
            await endpoints.dropInvoice()
        } }
        let wallet = FakePublicWallet()

        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1"], "The channel change's hints reach the invoice published")
    }

    func testAChannelChangeKeepsTheValidInvoicePublishedUntilItsReplacementExists() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        // The new channel has no route hints yet, then making an invoice fails for a while.
        source.invoiceLacksHints.withLock { $0 = true }
        await endpoints.dropInvoice()
        await endpoints.afterReceive(wallet)
        source.invoiceLacksHints.withLock { $0 = false }
        source.invoiceFails.withLock { $0 = true }
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertEqual(own.first?.payload, "lnbcrt1", "The still-valid invoice stays published")

        source.invoiceFails.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own.first?.payload, "lnbcrt2", "Its replacement takes over once it exists")
    }

    func testADetachForExitWithdrawsTheRailInvoiceWhenNoneReplacesIt() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        source.invoiceLacksHints.withLock { $0 = true }
        let withdrawn = await endpoints.railDetached()
        await endpoints.afterReceive(wallet)

        let own = await wallet.own
        XCTAssertTrue(withdrawn)
        XCTAssertEqual(own.map(\.identifier), [PaykitBitcoin.onchainIdentifier(address: address) ?? ""])
    }

    func testAnInvoiceMadeOnTheWrongSideWhileTheRailIsJudgedIsNeverPublished() async {
        let source = FakeSources(address: address)
        source.invoiceIsRail.withLock { $0 = false }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        // A refresh makes its invoice on the rail, and meanwhile the node is found to take the endpoint.
        await endpoints.dropInvoice()
        source.invoiceIsRail.withLock { $0 = true }
        source.duringInvoice.withLock { $0 = {
            source.invoiceIsRail.withLock { $0 = false }
            _ = await endpoints.invoiceNeedsRail(goesToRail: false)
        } }
        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1", "lnbcrt3"], "Only the invoice made after the judgement is published")
    }

    func testADetachForExitWithNoInvoiceKeptChangesNothing() async {
        let source = FakeSources(address: address)
        source.invoiceLacksHints.withLock { $0 = true }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        let synced = OSAllocatedUnfairLock(initialState: false)
        source.duringAddress.withLock { $0 = { synced.withLock { $0 = true } } }

        let withdrawn = await endpoints.railDetached()
        await endpoints.afterReceive(wallet)

        XCTAssertFalse(withdrawn)
        XCTAssertFalse(synced.withLock { $0 }, "Nothing changed, so no sync runs")
    }

    func testARailInvoiceMadeWhileSparkDetachesIsNeverPublished() async {
        let source = FakeSources(address: address)
        source.invoiceIsRail.withLock { $0 = true }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        source.duringInvoice.withLock { $0 = {
            source.invoiceIsRail.withLock { $0 = false }
            _ = await endpoints.railDetached()
        } }
        let wallet = FakePublicWallet()

        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt2"], "Only the invoice made after the detach is published")
        let paid = await endpoints.paymentReceived(paymentHash: "hash2")
        XCTAssertTrue(paid, "The published invoice is the kept one")
    }

    func testAChannelCloseWithdrawsTheInvoiceOnceNoChannelItsHintsNameIsOpen() async {
        let source = FakeSources(address: address)
        source.hintChannels.withLock { $0 = [1] }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        source.invoiceLacksHints.withLock { $0 = true }

        await endpoints.channelClosed(openChannels: [1])
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertEqual(own.first?.payload, "lnbcrt1", "Its hinted channel is still open, so it stays published")

        let withdrawn = await endpoints.channelClosed(openChannels: [2])
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertTrue(withdrawn, "Another channel still open doesn't make it payable")
        XCTAssertEqual(own.map(\.identifier), [PaykitBitcoin.onchainIdentifier(address: address) ?? ""])
    }

    func testAChannelCloseKeepsARailInvoiceAndOneWithUnrecordedHintsWhileAnyChannelIsOpen() async {
        let source = FakeSources(address: address)
        source.invoiceIsRail.withLock { $0 = true }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        source.invoiceLacksHints.withLock { $0 = true }

        var withdrawn = await endpoints.channelClosed(openChannels: [])
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertFalse(withdrawn)
        XCTAssertEqual(own.first?.payload, "lnbcrt1", "A rail invoice needs no channel")

        // A node invoice kept before its hints were recorded.
        source.invoiceLacksHints.withLock { $0 = false }
        source.invoiceIsRail.withLock { $0 = false }
        await endpoints.forgetInvoice()
        await endpoints.afterReceive(wallet)
        source.invoiceLacksHints.withLock { $0 = true }
        withdrawn = await endpoints.channelClosed(openChannels: [5])
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertFalse(withdrawn)
        XCTAssertEqual(own.first?.payload, "lnbcrt2", "Any open channel may be the one its hints name")

        withdrawn = await endpoints.channelClosed(openChannels: [])
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertTrue(withdrawn)
        XCTAssertEqual(own.map(\.identifier), [PaykitBitcoin.onchainIdentifier(address: address) ?? ""])
    }

    func testADetachForExitKeepsAnInvoiceOnTheNodesChannels() async {
        let source = FakeSources(address: address)
        source.invoiceIsRail.withLock { $0 = false }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        let synced = OSAllocatedUnfairLock(initialState: false)
        source.duringAddress.withLock { $0 = { synced.withLock { $0 = true } } }
        let withdrawn = await endpoints.railDetached()
        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertFalse(withdrawn)
        XCTAssertFalse(synced.withLock { $0 }, "It is neither marked stale nor replaced, though a new one could be made")
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1"])
    }

    @MainActor
    private func walletPublishing(_ endpoints: PaykitPublicEndpoints, to published: FakePublicWallet) -> WalletViewModel {
        let wallet = EndpointsWallet()
        wallet.publicEndpoints = endpoints
        wallet.publishPublicEndpoints = { await endpoints.sync(published) }
        return wallet
    }

    @MainActor
    func testPaidPublicInvoiceIsReplacedWithoutWaitingForMaintenanceRound() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let published = FakePublicWallet()
        await endpoints.sync(published)

        await walletPublishing(endpoints, to: published).refreshAfterPaymentReceived(paymentHash: "hash1")

        let sets = await published.sets
        XCTAssertEqual(sets.map { $0.first?.payload }, ["lnbcrt1", "lnbcrt2"])
    }

    @MainActor
    func testUnrelatedPaymentDoesNotSynchronizePublicEndpoints() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let published = FakePublicWallet()
        await endpoints.sync(published)
        let reads = await published.ownReads

        await walletPublishing(endpoints, to: published).refreshAfterPaymentReceived(paymentHash: "other-hash")

        let sets = await published.sets
        XCTAssertEqual(sets.count, 1)
        let readsAfter = await published.ownReads
        XCTAssertEqual(readsAfter, reads)
    }

    @MainActor
    func testLastChannelClosureWithdrawsPublicInvoiceWithoutForegroundRetry() async {
        let source = FakeSources(address: address)
        source.invoiceIsRail.withLock { $0 = false }
        source.hintChannels.withLock { $0 = [42] }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let published = FakePublicWallet()
        await endpoints.sync(published)
        source.invoiceFails.withLock { $0 = true }

        let wallet = walletPublishing(endpoints, to: published)

        await wallet.refreshAfterChannelClosed(channelId: "closed-channel", reason: nil)
        await endpoints.sync(published)
        var own = await published.own
        XCTAssertEqual(own.map(\.payload), ["lnbcrt1", address], "The node doesn't run, so nobody knows its open channels")

        await wallet.withdrawUnpayablePublicInvoice(openChannels: [])
        own = await published.own
        XCTAssertEqual(own.map(\.payload), [address], "No open channel can take a payment to it")
    }

    func testPersistedOnchainActivityRotatesPublicAddress() async throws {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        let lightning = Bitkit.LightningService.shared
        let stored = lightning.onchainActivityStored
        defer { lightning.onchainActivityStored = stored }
        lightning.onchainActivityStored = { await endpoints.markStale() }
        let next = Self.otherAddress

        do {
            try await lightning.persistOnchainActivity { throw URLError(.cannotWriteToFile) }
            XCTFail("The activity wasn't stored")
        } catch {}
        source.rotatedAddress.withLock { $0 = next }
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertEqual(own.last?.payload, address, "Only a stored activity shows the address used")

        try await lightning.persistOnchainActivity {}
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own.last?.payload, next)
        XCTAssertEqual(own.first?.payload, "lnbcrt1", "The unpaid invoice stays")
    }

    func testAPaidOrForgottenInvoiceIsWithdrawnEvenWhenNoReplacementCanBeMade() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        let onchainOnly = [PaykitBitcoin.onchainIdentifier(address: address) ?? ""]
        await endpoints.afterReceive(wallet)

        source.invoiceFails.withLock { $0 = true }
        await endpoints.paymentReceived(paymentHash: "hash1")
        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertEqual(own.map(\.identifier), onchainOnly, "A paid invoice is withdrawn")

        source.invoiceFails.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        source.invoiceFails.withLock { $0 = true }
        await endpoints.forgetInvoice()
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own.map(\.identifier), onchainOnly, "A forgotten invoice is withdrawn")
    }

    func testAWithdrawalPastItsDeadlineIsCancelledAndHoldsNoLaterSync() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        // Like a Paykit call, the held read ignores cancellation.
        await wallet.holdNextOwnRead()

        let started = ContinuousClock.now
        await RemoteCleanup(limit: .milliseconds(50)).run { _ in await endpoints.withdraw(wallet) }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "A sign-out or wipe goes on without the withdrawal")

        let next = FakePublicWallet()
        await endpoints.resume(PaykitOpenAttempt())
        let published = await withDeadline(.seconds(5)) {
            await endpoints.sync(next)
            return await next.own
        }
        XCTAssertEqual(published?.isEmpty, false, "The timed-out withdrawal was cancelled, so the next sync runs")
        await wallet.releaseOwnRead()
    }

    func testAWithdrawalDoesntWaitForAnInvoiceOrAddressASyncIsStillMaking() async {
        for hold in [\FakeSources.duringInvoice, \.duringAddress] {
            let source = FakeSources(address: address)
            let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
            let wallet = FakePublicWallet()
            await endpoints.afterReceive(wallet)
            await endpoints.forgetInvoice()
            // Like a node call, it ignores cancellation.
            let (held, release) = AsyncStream<Void>.makeStream()
            let (making, started) = AsyncStream<Void>.makeStream()
            source[keyPath: hold].withLock {
                $0 = {
                    started.finish()
                    await Task { for await _ in held {} }.value
                }
            }
            let syncing = Task { await endpoints.sync(wallet) }
            for await _ in making {}

            let withdrawn: Void? = await withDeadline(.seconds(5)) { await endpoints.withdraw(wallet) }

            XCTAssertNotNil(withdrawn, "The sync took none of the withdrawal's time")
            var published = await wallet.published
            XCTAssertEqual(published, [])
            release.finish()
            await syncing.value
            published = await wallet.published
            XCTAssertEqual(published, [], "What was being made is never published")
        }
    }

    func testTheEndpointsCountAsTakenDownOnlyOnceTheHomeserverHoldsTheWithdrawal() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        let (identity, appId) = (FakeSources.identity, FakePublicWallet.appId)
        await endpoints.afterReceive(wallet)
        var isTakenDown = await endpoints.isTakenDown(identity: identity, appId: appId)
        XCTAssertFalse(isTakenDown)

        await wallet.answerNextPublications(Array(repeating: .owed(error: "transport"), count: 1000))
        await RemoteCleanup(limit: .milliseconds(50)).run { _ in await endpoints.withdraw(wallet) }
        isTakenDown = await endpoints.isTakenDown(identity: identity, appId: appId)
        XCTAssertFalse(isTakenDown, "The homeserver doesn't hold it yet")

        await wallet.answerNextPublications([])
        await endpoints.withdraw(wallet)
        isTakenDown = await endpoints.isTakenDown(identity: identity, appId: appId)
        XCTAssertTrue(isTakenDown)
        isTakenDown = await endpoints.isTakenDown(identity: "pubky\(String(repeating: "b", count: 52))", appId: appId)
        XCTAssertFalse(isTakenDown, "Another identity's are still up")
        isTakenDown = await endpoints.isTakenDown(identity: identity, appId: Data(repeating: 9, count: 16))
        XCTAssertFalse(isTakenDown, "So are those another app of the identity published")

        await endpoints.forgetInvoice()
        isTakenDown = await endpoints.isTakenDown(identity: identity, appId: appId)
        XCTAssertTrue(isTakenDown, "Sign-out can forget the invoice without losing the withdrawal result")

        await endpoints.resume(PaykitOpenAttempt())
        isTakenDown = await endpoints.isTakenDown(identity: identity, appId: appId)
        XCTAssertFalse(isTakenDown, "The next feed publishes again")
    }

    func testAWithdrawalIsAskedForAgainOnlyWhileThatCanHelp() async {
        let failure = PaykitFakeFailure(code: "code")
        let refusals: [(WalletError?, PublicationState, Int)] = [
            (nil, .nothingAccepted, 1), (nil, .notPublishing, 1), (nil, .superseded, 1), (.Closed, .published, 0),
            (.Permanent(failure: failure), .published, 0), (.Recovery(failure: failure), .published, 0),
            (nil, .awaitingRead, 2), (.RetryLater(failure: failure), .published, 1),
        ]
        for (error, state, count) in refusals {
            let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
            let wallet = FakePublicWallet()
            await wallet.answerNextPublications([state])
            await wallet.failNextEdit(error)

            await endpoints.withdraw(wallet)

            switch state {
            case .nothingAccepted, .notPublishing, .superseded:
                let confirmed = await endpoints.isTakenDown(identity: FakeSources.identity, appId: FakePublicWallet.appId)
                XCTAssertFalse(confirmed, "No confirmed withdrawal on the homeserver for \(state)")
            default: break
            }
            let sets = await wallet.sets
            XCTAssertEqual(sets, Array(repeating: [], count: count), "\(String(describing: error)), \(state)")
        }
    }

    func testSomethingIsLeftToWithdrawUntilTheEndpointsAreDownAndNoContactHoldsAList() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-lists.json")
        defer { try? FileManager.default.removeItem(at: file) }
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        let lists = PaykitContactListFile(url: file)
        let identity = FakeSources.identity
        func isLeft() async -> Bool {
            await PaykitWalletService.hasLeftToWithdraw(of: identity, appId: FakePublicWallet.appId, endpoints: endpoints, lists: lists)
        }

        await endpoints.afterReceive(wallet)
        var left = await isLeft()
        XCTAssertTrue(left, "The endpoints are up")
        await endpoints.withdraw(wallet)
        left = await isLeft()
        XCTAssertFalse(left)

        try lists.update {
            $0.identity = identity
            $0.withdrawing = ["pubky\(String(repeating: "c", count: 52))"]
        }
        for (appId, isTheirs) in [(nil, true), (FakePublicWallet.appId, true), (Data([9]), false)] as [(Data?, Bool)] {
            try lists.update { $0.appId = appId }
            left = await isLeft()
            XCTAssertEqual(left, isTheirs, "A removed contact may still hold a list, but one of a replaced app went with it")
        }
        try lists.update { $0.appId = FakePublicWallet.appId }
        try lists.update { $0.identity = "pubky\(String(repeating: "b", count: 52))" }
        left = await isLeft()
        XCTAssertFalse(left, "It's another identity's")
        let push = PaykitPushContext.Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try FileManager.default.createDirectory(at: push.directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: push.directory) }
        let context = PaykitPushContext(identity: identity, appId: FakePublicWallet.appId, includesUsdt: false, names: [:], title: "", body: "")
        try push.save(context)
        try push.suspend(context.installation)
        for (appLeaves, isRemoved) in [(false, false), (true, false), (true, true)] {
            var enrollment = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            enrollment.appId = FakePublicWallet.appId
            enrollment.removedAppId = isRemoved ? FakePublicWallet.appId : nil
            let opens = await PaykitWalletService.opensOnceMore(
                enrollment, of: identity, appLeaves: appLeaves, push: nil, endpoints: endpoints, lists: lists
            )
            XCTAssertEqual(opens, appLeaves && !isRemoved, "Only one that leaves for good has to say whether another phone took over")
            let withdraws = await PaykitWalletService.opensOnceMore(
                enrollment, of: identity, appLeaves: appLeaves, push: push, endpoints: endpoints, lists: lists
            )
            XCTAssertEqual(withdraws, !isRemoved, "A remaining push registration alone needs withdrawal on sign-out")
        }
    }

    func testAnOlderWithdrawalThatEndsLateLeavesTheNewerOnesMark() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let (older, newer) = (FakePublicWallet(), FakePublicWallet())
        await older.holdNextEdit()
        let late = Task { await endpoints.withdraw(older) }
        await older.waitUntilEditIsHeld()
        // The older one's time is up, so the newer one doesn't wait for it.
        late.cancel()

        await endpoints.withdraw(newer)
        await older.releaseEdit()
        await late.value

        let isTakenDown = await endpoints.isTakenDown(identity: FakeSources.identity, appId: FakePublicWallet.appId)
        XCTAssertTrue(isTakenDown)
    }

    func testAnAddressThatCantBeCheckedStaysAndHoldsBackNeitherAPaidInvoiceNorUsdtTurnedOff() async {
        let source = FakeSources(address: address)
        source.usdt.withLock { $0 = true }
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        let identifier = PaykitBitcoin.onchainIdentifier(address: address) ?? ""
        let onchain = PublicEndpoint(identifier: identifier, payload: address)

        source.addressFails.withLock { $0 = true }
        source.usdt.withLock { $0 = false }
        await endpoints.paymentReceived(paymentHash: "hash1")
        await endpoints.afterReceive(wallet)

        var own = await wallet.own
        XCTAssertEqual(own, [PublicEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt2"), onchain])

        source.addressFails.withLock { $0 = false }
        source.rotatedAddress.withLock { $0 = Self.otherAddress }
        await endpoints.afterReceive(wallet)
        own = await wallet.own
        XCTAssertEqual(own.map(\.payload), ["lnbcrt2", Self.otherAddress], "The next receive checks the address again")
    }

    func testWithThePaykitUiOffEveryEndpointIsWithdrawn() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        // Nothing else marks the set stale: turning publishing off is change enough.
        source.publishing.withLock { $0 = false }
        await endpoints.afterReceive(wallet)

        let sets = await wallet.sets
        XCTAssertEqual(sets.last, [])
    }

    func testASyncForAWalletWhoseStartEndedPublishesNothing() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        let attempt = PaykitOpenAttempt()
        attempt.end()

        await endpoints.sync(wallet, in: attempt)

        let sets = await wallet.sets
        XCTAssertEqual(sets, [])
    }

    func testAnAddressReadStopsOnceTheWalletsStartEnds() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        let attempt = PaykitOpenAttempt()
        source.duringAddress.withLock { $0 = { attempt.end() } }

        await endpoints.sync(wallet, in: attempt)

        XCTAssertEqual(source.addressWasCurrent.withLock { $0 }, false, "No address is reserved for a wallet that closed")
        let sets = await wallet.sets
        XCTAssertEqual(sets, [])
    }

    func testARefusedEditIsRetriedAfterTheNextReceive() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.refuseNextEdits()

        await endpoints.afterReceive(wallet)
        var own = await wallet.own
        XCTAssertTrue(own.isEmpty)
        await endpoints.afterReceive(wallet)

        own = await wallet.own
        XCTAssertEqual(own.count, 2)
    }

    func testAChangeNotPublishedBeforeARestartIsWithdrawnAgainAndAcknowledged() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.raise(notice(id: "n1", withdrawn: [PaykitUsdt.identifier]))

        await endpoints.afterReceive(wallet)

        let removed = await wallet.removed
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(removed, [PaykitUsdt.identifier])
        XCTAssertEqual(acknowledged, ["n1"])
    }

    func testAChangeWhoseWithdrawalIsRefusedIsAcknowledgedOnlyAfterALaterReceive() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.raise(notice(id: "n1", withdrawn: [PaykitUsdt.identifier]))
        await wallet.refuseNextEdits()

        await endpoints.afterReceive(wallet)
        var acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [])

        await endpoints.afterReceive(wallet)
        let removed = await wallet.removed
        acknowledged = await wallet.acknowledged
        XCTAssertEqual(removed, [PaykitUsdt.identifier])
        XCTAssertEqual(acknowledged, ["n1"])
    }

    func testWithdrawTakesEveryEndpointDownAndDropsTheInvoice() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)

        await endpoints.withdraw(wallet)

        let own = await wallet.own
        XCTAssertTrue(own.isEmpty)
        XCTAssertNil(defaults.data(forKey: PaykitPublicEndpoints.invoiceKey))
    }

    func testAWithdrawalAsksAgainUntilTheHomeserverHoldsIt() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        await wallet.answerNextPublications([.owed(error: "transport"), .awaitingRecord])

        await endpoints.withdraw(wallet)

        let published = await wallet.published
        XCTAssertEqual(published, [], "The own copy was empty after the first call, the homeserver's only after the third")
    }

    /// A sign-out goes on asking, for as long as it has.
    func testAWithdrawalForAWipeEndsWithTheFirstFailedConnection() async {
        for code in ["transport", "transport_no_answer"] {
            let failure = PaykitFakeFailure(code: code)
            for error in [WalletError.RetryLater(failure: failure), .OutcomeUnknown(failure: failure), .NotSent(failure: failure)] {
                for isWipe in [true, false] {
                    let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
                    let wallet = FakePublicWallet()
                    await wallet.failNextEdit(error)

                    if isWipe {
                        let goesOn = await endpoints.withdraw(wallet, endsOffline: true)
                        XCTAssertFalse(goesOn, "\(error)")
                    } else {
                        await endpoints.withdraw(wallet)
                    }

                    let sets = await wallet.sets
                    XCTAssertEqual(sets.count, isWipe ? 0 : 1, "\(error)")
                }
            }
        }
    }

    func testAWithdrawalTellsWhetherMoreCanBeTakenBack() async {
        defer { PaykitWalletPause.shared.set(false) }
        func goesOn(_ prepare: (FakePublicWallet) async -> Void) async -> Bool {
            let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
            let wallet = FakePublicWallet()
            await prepare(wallet)
            return await endpoints.withdraw(wallet, endsOffline: true)
        }
        let failure = PaykitFakeFailure(code: "code")
        let offline = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let paused = WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        let reads: [(error: WalletError?, goesOn: Bool)] = [
            (nil, true), (.RetryLater(failure: failure), true), (offline, false), (paused, false),
        ]
        for (readError, expected) in reads {
            let afterRead = await goesOn {
                await $0.refuseNextEdits()
                await $0.set(catchUpError: readError)
            }
            XCTAssertEqual(afterRead, expected, "The read before it: \(String(describing: readError))")
        }
        for state in [PublicationState.published, .nothingAccepted, .notPublishing, .superseded] {
            let answered = await goesOn { await $0.answerNextPublications([state]) }
            XCTAssertTrue(answered, "\(state)")
        }
        let refused = await goesOn { await $0.failNextEdit(.Permanent(failure: failure)) }
        XCTAssertTrue(refused)
        let removed = await goesOn { await $0.removeApp() }
        XCTAssertTrue(removed)
        let isPaused = await goesOn { await $0.standStill() }
        XCTAssertFalse(isPaused, "What is shared is the other phone's now")
    }

    func testAWithdrawalOfAnAppThatWasRemovedEndsAtOnce() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.removeApp()

        let ended: Bool? = await withDeadline(.seconds(5)) {
            await endpoints.withdraw(wallet)
            return true
        }

        XCTAssertEqual(ended, true, "A removed app writes nothing any more, so a sign-out doesn't wait for it")
        let isTakenDown = await endpoints.isTakenDown(identity: FakeSources.identity, appId: FakePublicWallet.appId)
        XCTAssertFalse(isTakenDown)
    }

    func testAWalletAnotherPhoneTookOverWithdrawsNothing() async {
        defer { PaykitWalletPause.shared.set(false) }
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        let before = await wallet.published
        await wallet.standStill()

        let ended: Bool? = await withDeadline(.seconds(5)) {
            await endpoints.withdraw(wallet)
            return true
        }

        XCTAssertEqual(ended, true, "The endpoints are the other phone's, so a sign-out doesn't wait for it")
        let removed = await endpoints.isTakenDown(identity: FakeSources.identity, appId: FakePublicWallet.appId)
        XCTAssertFalse(removed, "A different phone taking over does not confirm withdrawal")
        XCTAssertTrue(PaykitWalletPause.shared.stands)
        let published = await wallet.published
        XCTAssertFalse(before.isEmpty)
        XCTAssertEqual(published, before)
    }

    /// A wallet just loaded holds the record as it was saved here, while another phone of the same app may have
    /// published a newer one, which Paykit takes over as it reads the feed.
    func testAWithdrawalTakesDownWhatANewerRecordOfAnotherPhoneOffers() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.holdNewerRecord([PublicEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc")])

        await endpoints.withdraw(wallet)

        let own = await wallet.own
        let published = await wallet.published
        XCTAssertEqual(own, [])
        XCTAssertEqual(published, [])
    }

    func testAWithdrawalThatWaitsForAReadIsMadeAfterALaterReceive() async {
        // The feed isn't read to its end, also not by a read of its own, or the app's signer has to renew it first.
        for (code, refusals) in [("record_read_owed", 2), ("record_renewal_refused", 1)] {
            let source = FakeSources(address: address)
            source.publishing.withLock { $0 = false }
            let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
            let wallet = FakePublicWallet()
            let offered = [PublicEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc")]
            await wallet.holdNewerRecord(offered)
            await wallet.refuseNextEdits(Array(repeating: code, count: refusals))

            await endpoints.withdraw(wallet)

            var published = await wallet.published
            XCTAssertEqual(published, offered, "Not asked for again without a receive: \(code)")
            let reads = await wallet.feedReads
            XCTAssertEqual(reads, refusals - 1, code)
            let isTakenDown = await endpoints.isTakenDown(identity: FakeSources.identity, appId: FakePublicWallet.appId)
            XCTAssertFalse(isTakenDown, code)

            await endpoints.resume(PaykitOpenAttempt())
            await wallet.readFeed()
            await endpoints.afterReceive(wallet)
            published = await wallet.published
            XCTAssertEqual(published, [], code)
        }
    }

    /// Paykit reads only a part of the feed for an edit.
    func testAWithdrawalThatWaitsForAReadReadsTheFeedOnceItself() async {
        for (readFails, refusals, sets) in [(false, 1, 1), (false, 2, 0), (true, 1, 0)] {
            let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
            let wallet = FakePublicWallet()
            await wallet.holdNewerRecord([PublicEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc")])
            await wallet.refuseNextEdits(Array(repeating: "record_read_owed", count: refusals))
            await wallet.set(catchUpError: readFails ? URLError(.timedOut) : nil)

            let ended: Bool? = await withDeadline(.seconds(5)) {
                await endpoints.withdraw(wallet)
                return true
            }

            let name = "read fails: \(readFails), refused: \(refusals)"
            XCTAssertEqual(ended, true, name)
            let (reads, made) = await (wallet.feedReads, wallet.sets)
            XCTAssertEqual(reads, 1, name)
            XCTAssertEqual(made, Array(repeating: [], count: sets), name)
            let isTakenDown = await endpoints.isTakenDown(identity: FakeSources.identity, appId: FakePublicWallet.appId)
            XCTAssertEqual(isTakenDown, sets == 1, name)
        }
    }

    func testAReadThatNeverEndsHoldsASignOutNoLongerThanItsLimit() async {
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.refuseNextEdits(["record_read_owed"])
        await wallet.holdNextRead()

        let ended: Bool? = await withDeadline(.seconds(2)) {
            await RemoteCleanup(limit: .milliseconds(200)).run { _ in await endpoints.withdraw(wallet) }
            return true
        }

        XCTAssertEqual(ended, true)
        var reads = await wallet.feedReads
        XCTAssertEqual(reads, 1)
        await wallet.releaseRead()
        try? await Task.sleep(for: .milliseconds(100))
        reads = await wallet.feedReads
        let sets = await wallet.sets
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(sets, [], "Nothing is withdrawn once its time is over")
    }

    /// The refusal of a wallet that was closed since, as when this phone took the wallet back.
    func testALateRefusalOfAClosedWalletPausesNothing() async {
        defer { PaykitWalletPause.shared.set(false) }
        let endpoints = PaykitPublicEndpoints(sources: FakeSources(address: address).sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.holdNextRefusal()
        await wallet.standStill()
        let withdrawal = Task { await endpoints.withdraw(wallet) }
        await wallet.waitUntilEditIsHeld()

        PaykitWalletPause.shared.set(false)
        await wallet.releaseEdit()
        await withdrawal.value

        XCTAssertFalse(PaykitWalletPause.shared.stands)
    }

    func testAnOwedWithdrawalGoesOnWhenTheProfileIsDeletedOrTheUserSignsOut() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await endpoints.afterReceive(wallet)
        await wallet.answerNextPublications([.owed(error: "transport")])
        source.publishing.withLock { $0 = false }
        await endpoints.afterReceive(wallet)
        let own = await wallet.own
        var published = await wallet.published
        XCTAssertEqual(own, [])
        XCTAssertEqual(published.count, 2, "The homeserver still offers what the own copy no longer holds")

        await endpoints.withdraw(wallet)

        published = await wallet.published
        XCTAssertEqual(published, [])
    }

    func testAPublicationTheHomeserverOwesIsAskedForAgainAfterTheNextReceive() async {
        let source = FakeSources(address: address)
        let endpoints = PaykitPublicEndpoints(sources: source.sources, defaults: defaults)
        let wallet = FakePublicWallet()
        await wallet.answerNextPublications([.owed(error: "transport")])
        await endpoints.afterReceive(wallet)
        var published = await wallet.published
        XCTAssertEqual(published, [])

        await endpoints.afterReceive(wallet)
        await endpoints.afterReceive(wallet)

        published = await wallet.published
        let sets = await wallet.sets
        XCTAssertEqual(published.count, 2)
        XCTAssertEqual(sets.count, 2, "Nothing is asked again once the homeserver holds it")
    }

    private func notice(id: String, withdrawn: [String]) -> WalletNotice {
        WalletNotice(
            id: id, kind: .publicEndpointChangeNotPublished, settlement: nil, attemptId: nil, messageId: nil, counterparty: nil,
            settlementMarks: [], requestHash: nil, messageHash: nil, raisedAtMs: 0, lostFromMs: nil, lostUntilMs: nil,
            endpointsWithdrawn: withdrawn, endpointsOffered: [], endpointsChanged: [], stop: nil, requestCount: nil, mostCounted: []
        )
    }
}

private final class FakeSources: Sendable {
    static let identity = "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o"

    let publishing = OSAllocatedUnfairLock(initialState: true)
    let usdt = OSAllocatedUnfairLock(initialState: false)
    let clock = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000)
    let invoices = OSAllocatedUnfairLock(initialState: 0)
    let invoiceFails = OSAllocatedUnfairLock(initialState: false)
    let invoiceLacksHints = OSAllocatedUnfairLock(initialState: false)
    let hintChannels = OSAllocatedUnfairLock<[UInt64]?>(initialState: nil)
    let invoiceIsRail = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    let usdtFails = OSAllocatedUnfairLock(initialState: false)
    /// Payment hashes the wallet received, with or without the app open.
    let paidHashes = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    let paidReadFails = OSAllocatedUnfairLock(initialState: false)
    /// Runs once, while the next invoice is being made.
    let duringInvoice = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
    let addressFails = OSAllocatedUnfairLock(initialState: false)
    /// Runs once, while the next address is read.
    let duringAddress = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
    /// Whether the address read still counted as current once it was read.
    let addressWasCurrent = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    let address: String
    /// The address after the first one was used.
    let rotatedAddress = OSAllocatedUnfairLock<String?>(initialState: nil)

    init(address: String) {
        self.address = address
    }

    var sources: PaykitPublicEndpoints.Sources {
        PaykitPublicEndpoints.Sources(
            isPublishing: { self.publishing.withLock { $0 } },
            includesUsdt: { self.usdt.withLock { $0 } },
            invoice: {
                let lacksHints = self.invoiceLacksHints.withLock { $0 }
                if let during = self.duringInvoice.withLock({ during in defer { during = nil }; return during }) {
                    await during()
                }
                if self.invoiceFails.withLock({ $0 }) {
                    throw URLError(.notConnectedToInternet)
                }
                if lacksHints {
                    return nil
                }
                let count = self.invoices.withLock { $0 += 1; return $0 }
                return .init(
                    bolt11: "lnbcrt\(count)", paymentHash: "hash\(count)", expiresAt: self.clock.withLock { $0 } + 86400,
                    isRail: self.invoiceIsRail.withLock { $0 }, hintChannels: self.hintChannels.withLock { $0 }
                )
            },
            isInvoicePaid: { hash in
                if self.paidReadFails.withLock({ $0 }) {
                    throw URLError(.notConnectedToInternet)
                }
                return self.paidHashes.withLock { $0.contains(hash) }
            },
            address: { _, isCurrent in
                if let during = self.duringAddress.withLock({ during in defer { during = nil }; return during }) {
                    await during()
                }
                let isCurrent = isCurrent()
                self.addressWasCurrent.withLock { $0 = isCurrent }
                if self.addressFails.withLock({ $0 }) {
                    throw URLError(.notConnectedToInternet)
                }
                return self.rotatedAddress.withLock { $0 } ?? self.address
            },
            usdtAddress: {
                if self.usdtFails.withLock({ $0 }) {
                    throw URLError(.notConnectedToInternet)
                }
                return PaykitPublicEndpointsTests.usdtAddress
            },
            now: { self.clock.withLock { $0 } },
            publicKey: { _ in Self.identity }
        )
    }
}

private final class EndpointsWallet: WalletViewModel {
    override func refreshAndSyncState() async {}
    override func refreshBip21(forceRefreshBolt11 _: Bool = false, reportsError _: Bool = true) async throws {}
}

private actor FakePublicWallet: PaykitPublicEndpointsWallet {
    private(set) var own: [PublicEndpoint] = []
    /// What the homeserver holds, which follows `own` only with a publication answered as published.
    private(set) var published: [PublicEndpoint] = []
    private var publicationAnswers: [PublicationState] = []
    private(set) var sets: [[PublicEndpoint]] = []
    private(set) var removed: [String] = []
    private(set) var acknowledged: [String] = []
    private var pending: [WalletNotice] = []
    /// The record another phone of the same app published, which the next read of the feed takes over.
    private var newer: [PublicEndpoint]?
    private var nextRefusals: [String] = []
    private var isAppRemoved = false
    private var isPaused = false
    private var hangsOnce = false
    private var holdsNextOwnRead = false
    private var heldOwnRead: CheckedContinuation<Void, Never>?
    private var holdsNextEdit = false
    private var heldEdit: CheckedContinuation<Void, Never>?
    private(set) var ownReads = 0

    func holdNextOwnRead() {
        holdsNextOwnRead = true
    }

    func releaseOwnRead() {
        heldOwnRead?.resume()
        heldOwnRead = nil
    }

    func holdNextEdit() {
        holdsNextEdit = true
    }

    private var holdsNextRefusal = false

    func holdNextRefusal() {
        holdsNextRefusal = true
    }

    func waitUntilEditIsHeld() async {
        while heldEdit == nil {
            await Task.yield()
        }
    }

    func releaseEdit() {
        heldEdit?.resume()
        heldEdit = nil
    }

    func hangOnce() {
        hangsOnce = true
    }

    func answerNextPublications(_ answers: [PublicationState]) {
        publicationAnswers = answers
    }

    private func publish() -> PublicationState {
        let state = publicationAnswers.isEmpty ? .published : publicationAnswers.removeFirst()
        if state == .published {
            published = own
        }
        return state
    }

    func refuseNextEdits(_ codes: [String] = ["record_read_owed"]) {
        nextRefusals = codes
    }

    private(set) var feedReads = 0
    private var catchUpError: Error?
    private var holdsNextRead = false
    private var heldRead: CheckedContinuation<Void, Never>?

    func set(catchUpError: Error?) {
        self.catchUpError = catchUpError
    }

    func holdNextRead() {
        holdsNextRead = true
    }

    func releaseRead() {
        heldRead?.resume()
        heldRead = nil
    }

    func catchUp() async throws -> PaykitFeedReadEnd {
        feedReads += 1
        if holdsNextRead {
            holdsNextRead = false
            // Like a Paykit call, this read ignores cancellation.
            await withCheckedContinuation { heldRead = $0 }
        }
        if let catchUpError {
            throw catchUpError
        }
        return .complete
    }

    func removeApp() {
        isAppRemoved = true
    }

    func standStill() {
        isPaused = true
    }

    private var nextEditError: WalletError?

    func failNextEdit(_ error: WalletError?) {
        nextEditError = error
    }

    func holdNewerRecord(_ endpoints: [PublicEndpoint]) {
        newer = endpoints
        published = endpoints
    }

    func readFeed() {
        own = newer ?? own
        newer = nil
    }

    /// The first edit after a load reads the feed itself, and is refused while that read is owed.
    private func beginEdit() throws {
        if isAppRemoved {
            throw WalletError.NeedsUser(failure: PaykitFakeFailure(code: "app_removed"))
        }
        if isPaused {
            throw WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        }
        if let error = nextEditError {
            nextEditError = nil
            throw error
        }
        if !nextRefusals.isEmpty {
            throw WalletError.RetryLater(failure: PaykitFakeFailure(code: nextRefusals.removeFirst()))
        }
        readFeed()
    }

    func raise(_ notice: WalletNotice) {
        pending.append(notice)
    }

    func identity() async throws -> Data {
        Data(repeating: 7, count: 32)
    }

    static let appId = Data(repeating: 1, count: 16)

    func appId() async throws -> Data {
        Self.appId
    }

    func ownPublicEndpoints() async throws -> [PublicEndpoint] {
        ownReads += 1
        if holdsNextOwnRead {
            holdsNextOwnRead = false
            // Like a Paykit call, this read ignores cancellation.
            await withCheckedContinuation { heldOwnRead = $0 }
        }
        if hangsOnce {
            hangsOnce = false
            try await Task.sleep(for: .seconds(60))
        }
        return own
    }

    func setPublicEndpoints(endpoints: [PublicEndpoint], expiresAtMs: UInt64?) async throws -> PublicationState {
        do {
            try beginEdit()
        } catch {
            if holdsNextRefusal {
                holdsNextRefusal = false
                await withCheckedContinuation { heldEdit = $0 }
            }
            throw error
        }
        if holdsNextEdit {
            holdsNextEdit = false
            // Like a Paykit call, this edit ignores cancellation.
            await withCheckedContinuation { heldEdit = $0 }
        }
        sets.append(endpoints)
        own = endpoints
        return publish()
    }

    func withdrawPublicEndpoints() async throws -> PublicationState {
        try await setPublicEndpoints(endpoints: [], expiresAtMs: nil)
    }

    func removePublicEndpoint(identifier: String) async throws -> PublicationState {
        try beginEdit()
        removed.append(identifier)
        own.removeAll { $0.identifier == identifier }
        return publish()
    }

    func notices() async throws -> [WalletNotice] {
        pending
    }

    func acknowledgeNotice(id: String) async throws {
        acknowledged.append(id)
        pending.removeAll { $0.id == id }
    }
}
