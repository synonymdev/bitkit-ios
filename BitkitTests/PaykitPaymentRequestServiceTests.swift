@testable import Bitkit
import XCTest

final class PaykitPaymentRequestServiceTests: XCTestCase {
    func testRecipientEmptyStateWaitsForFinishedDiscovery() {
        func state(_ query: String, _ status: PaykitPaymentRequestTargetsStatus, hasTargets: Bool = false) -> PaykitRecipientEmptyState? {
            PaykitRecipientEmptyState(hasRecipients: false, hasEligibleTargets: hasTargets, query: query, status: status)
        }
        XCTAssertNil(PaykitRecipientEmptyState(hasRecipients: true, hasEligibleTargets: true, query: "", status: .loading))
        XCTAssertNil(PaykitRecipientEmptyState(hasRecipients: true, hasEligibleTargets: true, query: "", status: .failed))
        XCTAssertEqual(state("", .loading), .loading)
        XCTAssertEqual(state("bob", .loading), .loading)
        XCTAssertEqual(state("", .failed), .failed)
        XCTAssertEqual(state("bob", .failed), .failed)
        XCTAssertEqual(state("bob", .failed, hasTargets: true), .noMatch)
        XCTAssertEqual(state("", .failed, hasTargets: true), .failed)
        XCTAssertEqual(state(" ", .loaded), .unavailable)
        XCTAssertEqual(state("bob", .loaded), .noMatch)
    }

    @MainActor
    private func manager(
        _ keys: [String], hasDispatchApp: @escaping @Sendable (String) async throws -> Bool
    ) -> ContactsManager {
        // With Paykit on, setting the contacts would start a check of its own.
        let manager = ContactsManager(hasDispatchApp: hasDispatchApp, isPaykitUIEnabled: { false })
        manager.contacts = keys.map { PubkyContact(publicKey: $0, profile: .placeholder(publicKey: $0)) }
        manager.hasLoaded = true
        return manager
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private func key(_ character: Character) -> String {
        "pubky" + String(repeating: character, count: 52)
    }

    @MainActor
    func testTheTargetsStatusFollowsTheContactsLoad() {
        let manager = ContactsManager()
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .loading)
        XCTAssertEqual(manager.paymentRequestTargetsStatus(isSignInDeferred: true), .failed, "Nothing loads them")
        XCTAssertEqual(manager.paymentRequestTargets, [])

        manager.loadErrorMessage = "failed"
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .failed)

        manager.hasLoaded = true
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .loaded, "No contacts, so none to check")
        XCTAssertEqual(manager.paymentRequestTargetsStatus(isSignInDeferred: true), .loaded)
    }

    @MainActor
    func testTheTargetsAreStillLoadingWhileTheWalletOpensWithoutTheSignIn() {
        let starts = PaykitWalletStarts()
        starts.begin()
        let manager = ContactsManager(walletStarts: starts, isPaykitUIEnabled: { false })
        XCTAssertEqual(manager.paymentRequestTargetsStatus(isSignInDeferred: true), .loading)

        manager.contacts = [PubkyContact(publicKey: key("y"), profile: .placeholder(publicKey: key("y")))]
        XCTAssertEqual(manager.paymentRequestTargetsStatus(isSignInDeferred: true), .loading, "Remembered, but none is offered yet")
    }

    @MainActor
    func testOnlyAContactKnownToUseNoPaykitAppIsNotOffered() async throws {
        let (withApp, withoutApp, unreadable) = (key("y"), key("b"), key("n"))
        let manager = manager([withApp, withoutApp, unreadable]) { publicKey in
            if publicKey == unreadable {
                throw PubkyServiceError.profileNotFound
            }
            return publicKey == withApp
        }
        XCTAssertEqual(manager.paymentRequestTargetsStatus, .loading)
        XCTAssertEqual(manager.paymentRequestTargets, [], "None is offered before it was checked")

        manager.refreshPaymentRequestReach()
        try await waitUntil { manager.paymentRequestTargetsStatus == .loaded }

        XCTAssertEqual(manager.paymentRequestTargets.map(\.publicKey), [withApp, unreadable])
        XCTAssertEqual(manager.paymentRequestTarget(publicKey: String(withApp.dropFirst("pubky".count)))?.publicKey, withApp)
        XCTAssertNil(manager.paymentRequestTarget(publicKey: withoutApp))
    }

    @MainActor
    func testEveryContactIsCheckedOnceAndAsksAgainOnlyWhileNotKnownToBeReachable() async throws {
        let calls = Calls()
        let keys = "ybndrfg8ejkmcpqxot1uwisza345".map(key)
        let manager = manager(keys) { publicKey in
            await calls.add(publicKey) == 1 ? publicKey != keys[0] : true
        }

        manager.refreshPaymentRequestReach()
        manager.refreshPaymentRequestReach()
        try await waitUntil { manager.paymentRequestTargetsStatus == .loaded }
        XCTAssertEqual(manager.paymentRequestTargets.count, keys.count - 1)
        var counts = await calls.counts
        XCTAssertEqual(counts, Dictionary(uniqueKeysWithValues: keys.map { ($0, 1) }))

        manager.refreshPaymentRequestReach()
        try await waitUntil { manager.paymentRequestTargets.count == keys.count }
        counts = await calls.counts
        XCTAssertEqual(counts[keys[0]], 2)
        XCTAssertEqual(counts.values.reduce(0, +), keys.count + 1)
    }

    @MainActor
    func testAFailedCheckKeepsWhatAnEarlierOneTold() async throws {
        let calls = Calls()
        let manager = manager([key("y")]) { publicKey in
            if await calls.add(publicKey) > 1 {
                throw PubkyServiceError.profileNotFound
            }
            return false
        }
        manager.refreshPaymentRequestReach()
        try await waitUntil { manager.paymentRequestTargetsStatus == .loaded }

        manager.refreshPaymentRequestReach()
        for _ in 0 ..< 300 {
            if await calls.counts[key("y")] == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(manager.paymentRequestTargets, [])
    }

    @MainActor
    func testAContactWhoseCheckTakesTooLongIsOfferedUntilItEnds() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let manager = manager([key("y")]) { _ in
            for await _ in gate.stream {}
            return false
        }

        manager.refreshPaymentRequestReach(timeout: .milliseconds(20))
        try await waitUntil { manager.paymentRequestTargetsStatus == .loaded }
        XCTAssertEqual(manager.paymentRequestTargets.map(\.publicKey), [key("y")])

        gate.continuation.finish()
        try await waitUntil { manager.paymentRequestTargets.isEmpty }
    }

    @MainActor
    func testPayWaitsForTheCheckOfTheContactBeforeItOffersARequest() async throws {
        for hasApp in [true, false] {
            let gate = AsyncStream<Void>.makeStream()
            let manager = manager([key("y"), key("b")]) { _ in
                for await _ in gate.stream {}
                return hasApp
            }
            manager.refreshPaymentRequestReach(of: key("y"))
            XCTAssertEqual(manager.paymentRequestTargets, [], "Not known at the tap")
            let answer = Task { await manager.canRequestPayment(from: key("y"), waitingAtMost: .seconds(30)) }
            try await Task.sleep(for: .milliseconds(100))
            gate.continuation.finish()

            let canRequest = await answer.value
            XCTAssertEqual(canRequest, hasApp)
            XCTAssertNil(manager.paymentRequestReach[key("b")], "Only the contact shown is checked")
        }
    }

    @MainActor
    func testPayWaitsNoLongerThanTwoSecondsAndNotForAnUnsavedContact() async {
        let manager = manager([key("y")]) { _ in
            try await Task.sleep(for: .seconds(60))
            return false
        }
        manager.refreshPaymentRequestReach()

        let unanswered = await manager.canRequestPayment(from: key("y"), waitingAtMost: .milliseconds(100))
        XCTAssertTrue(unanswered, "Sending the request finds out")
        let start = ContinuousClock.now
        let unsaved = await manager.canRequestPayment(from: key("b"), waitingAtMost: .seconds(30))
        XCTAssertFalse(unsaved)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    }

    func testAnUncheckedContactIsOfferedAfterFiveSeconds() {
        XCTAssertEqual(ContactsManager.paymentRequestReachTimeout, .seconds(5))
    }

    @MainActor
    func testACheckThatEndsAfterAResetTellsNothing() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let manager = manager([key("y")]) { _ in
            for await _ in gate.stream {}
            return true
        }
        manager.refreshPaymentRequestReach(timeout: .milliseconds(20))

        manager.reset()
        gate.continuation.finish()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(manager.paymentRequestReach.isEmpty)
    }

    @MainActor
    func testAContactSavedAgainIsCheckedAnew() async throws {
        let calls = Calls()
        let (removed, kept) = (key("y"), key("b"))
        let manager = manager([removed, kept]) { publicKey in
            await calls.add(publicKey) == 1
        }
        let saved = manager.contacts
        manager.refreshPaymentRequestReach()
        try await waitUntil { manager.paymentRequestTargets.count == 2 }

        manager.contacts = saved.filter { $0.publicKey == kept }
        XCTAssertNil(manager.paymentRequestReach[removed])
        manager.contacts = saved
        manager.refreshPaymentRequestReach()
        try await waitUntil { manager.paymentRequestTargetsStatus == .loaded }
        XCTAssertEqual(manager.paymentRequestTargets.map(\.publicKey), [kept])

        manager.contacts = []
        XCTAssertTrue(manager.paymentRequestReach.isEmpty)
    }

    @MainActor
    func testACheckOfARemovedContactTellsNothingOfItSavedAgain() async throws {
        let calls = Calls()
        let gate = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let publicKey = key("y")
        let manager = manager([publicKey]) { publicKey in
            guard await calls.add(publicKey) == 1 else { return false }
            started.continuation.finish()
            for await _ in gate.stream {}
            return true
        }
        let saved = manager.contacts
        manager.refreshPaymentRequestReach(timeout: .milliseconds(100))
        // The held check must be the removed contact's, however late it starts.
        for await _ in started.stream {}

        manager.contacts = []
        manager.contacts = saved
        manager.refreshPaymentRequestReach()
        try await waitUntil { manager.paymentRequestReach[publicKey] == .unreachable }
        gate.continuation.finish()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(manager.paymentRequestReach[publicKey], .unreachable)
    }

    func testTheIdentityDocumentListsAnApp() throws {
        func document(_ body: String) -> Data {
            let base64url = Data(body.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return Data(#"{"body":"\#(base64url)","sig":"c2ln"}"#.utf8)
        }
        // Padded so that each body length leaves another base64 remainder.
        for padding in ["", "a", "ab", "??>>"] {
            XCTAssertTrue(try DispatchIdentityDocument.listsAnApp(
                document(#"{"v":1,"kind":"\#(padding)","apps":[{"app_id":"bitkit","cert":"hash"}]}"#)
            ))
            XCTAssertFalse(try DispatchIdentityDocument.listsAnApp(document(#"{"v":1,"kind":"\#(padding)","apps":[]}"#)))
        }
        for unreadable in [Data(), Data("{}".utf8), Data(#"{"body":"%%%"}"#.utf8), document("{}"), document("not json")] {
            XCTAssertThrowsError(try DispatchIdentityDocument.listsAnApp(unreadable))
        }
    }

    private actor Calls {
        private(set) var counts: [String: Int] = [:]

        func add(_ publicKey: String) -> Int {
            counts[publicKey, default: 0] += 1
            return counts[publicKey] ?? 0
        }
    }

    func testAcceptedEndpointsAreTheOnesTheWalletCanBePaidAt() {
        let onchain = PaykitBitcoin.onchainIdentifiers()
        XCTAssertEqual(
            PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(canReceiveLightning: true, isUsdtEnabled: true),
            [PaykitBitcoin.lightningBolt11] + onchain + [PaykitUsdt.identifier]
        )
        XCTAssertEqual(
            PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(canReceiveLightning: false, isUsdtEnabled: false), onchain
        )
    }

    func testEachPaymentOptionNamesItsOwnEndpoints() {
        let available = PaykitPaymentRequestService.acceptedPaymentEndpointIdentifiers(canReceiveLightning: true, isUsdtEnabled: true)
        XCTAssertEqual(PaykitPaymentOption.savings.endpoints(in: available), PaykitBitcoin.onchainIdentifiers())
        XCTAssertEqual(PaykitPaymentOption.spending.endpoints(in: available), [PaykitBitcoin.lightningBolt11])
        XCTAssertEqual(PaykitPaymentOption.usdt.endpoints(in: available), [PaykitUsdt.identifier])
    }
}
