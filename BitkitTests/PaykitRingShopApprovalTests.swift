@testable import Bitkit
import Foundation
import Paykit
import XCTest

final class PaykitRingShopApprovalTests: XCTestCase {
    private let choice = PaykitShopConnection.Choice(accountName: "Shop", accountId: UUID(), usdtAddress: "0x01")

    @MainActor
    func testRingOpensWithTheShopsOwnLinkOnceItIsSaved() async throws {
        let ring = FakeRing()
        ring.whileOpening = { XCTAssertEqual(try ring.state()?.step, .waiting) }

        try await ring.approval().ask(link: shopTestAuthUrl(), pubky: ring.pubky, choice: choice)

        XCTAssertEqual(ring.opened.count, 1)
        XCTAssertEqual(ring.opened.first?.absoluteString.hasPrefix("pubkyring://\(shopTestAuthUrl())&spk=\(ring.pubky)&x-source=Bitkit&"), true)
        XCTAssertEqual(try ring.state()?.choice, choice)
    }

    @MainActor
    func testRingThatDoesntOpenLeavesNothing() async throws {
        let ring = FakeRing()
        ring.opens = false

        await assertEnding(.failed) { try await ring.approval().ask(link: shopTestAuthUrl(), pubky: ring.pubky, choice: self.choice) }

        XCTAssertNil(try ring.state())
    }

    /// The return finds the link and the choice in a relaunched Bitkit as in the one that asked.
    @MainActor
    func testEachReturnMeansOneThing() async throws {
        let link = shopTestAuthUrl()
        let returns: [(name: String, code: String?, ending: PaykitRingShopApproval.Ending, step: PaykitRingShopState.Step?)] = [
            ("x-success", nil, .approved, .approved), ("x-error", "dispatch-pending/unconfirmed", .unconfirmed, .unconfirmed),
            ("x-cancel", nil, .cancelled, nil), ("x-error", "dispatch-refused/label-taken", .labelTaken, nil),
            ("x-error", "dispatch-refused/origin", .refused, nil),
            ("x-error", "dispatch-pending/retry", .failed, .waiting), ("x-error", "dispatch-pending/clock", .failed, .waiting),
            ("x-error", "AUTH_ERROR", .failed, .waiting), ("x-error", nil, .failed, .waiting),
        ]
        for (name, code, ending, step) in returns {
            for isRelaunched in [false, true] {
                let ring = FakeRing()
                var approval = ring.approval()
                try await approval.ask(link: link, pubky: ring.pubky, choice: choice)
                if isRelaunched {
                    approval = ring.approval()
                }

                let received = try approval.receive(ring.returnLink(name, code: code))

                let isApproved = step == .approved || step == .unconfirmed
                XCTAssertEqual(received?.link, link, name)
                XCTAssertEqual(received?.ending, ending, code ?? name)
                XCTAssertEqual(try ring.state()?.step, step, code ?? name)
                XCTAssertEqual(approval.approvedLink, isApproved ? link : nil, code ?? name)
                XCTAssertEqual(approval.approvedChoice(for: link), isApproved ? choice : nil, code ?? name)
                // The profile may not be loaded yet.
                XCTAssertEqual(approval.approvedPubky(for: link), isApproved ? ring.pubky : nil, code ?? name)
                XCTAssertNil(approval.approvedChoice(for: shopTestAuthUrl(shop: 8)))
                let outcome = try approval.outcome(of: link, pubky: ring.pubky)
                XCTAssertEqual(outcome, step == .approved ? .completed : step == .unconfirmed ? .unconfirmed : nil, code ?? name)
            }
        }
    }

    @MainActor
    func testReturnOfAnotherRequestIsIgnored() async throws {
        let ring = FakeRing()
        let approval = ring.approval()
        try await approval.ask(link: shopTestAuthUrl(shop: 8), pubky: ring.pubky, choice: choice)
        let earlier = try ring.returnLink("x-success")
        try await approval.ask(link: shopTestAuthUrl(), pubky: ring.pubky, choice: choice)

        XCTAssertNil(approval.receive(earlier))
        XCTAssertEqual(try ring.state()?.step, .waiting)
        XCTAssertNil(approval.approvedLink)

        XCTAssertEqual(try approval.receive(ring.returnLink("x-success"))?.ending, .approved)
        XCTAssertNil(try approval.receive(ring.returnLink("x-cancel")), "Ring answered already")
        XCTAssertEqual(try ring.state()?.step, .approved)
    }

    /// The link's time doesn't start over, and what the user chose last counts.
    @MainActor
    func testAskingAgainKeepsTheReturnAndTheTimeOfTheLink() async throws {
        let ring = FakeRing()
        let approval = ring.approval()
        let link = shopTestAuthUrl()
        try await approval.ask(link: link, pubky: ring.pubky, choice: choice)
        let first = try XCTUnwrap(ring.state())
        ring.now += 299
        let other = PaykitShopConnection.Choice(accountName: "Other", accountId: nil, usdtAddress: nil)

        try await approval.ask(link: link, pubky: ring.pubky, choice: other)

        let second = try XCTUnwrap(ring.state())
        XCTAssertEqual(second.returnNonce, first.returnNonce)
        XCTAssertEqual(second.expiresAt, first.expiresAt)
        XCTAssertEqual(second.choice, other)
        XCTAssertNil(try approval.outcome(of: link, pubky: ring.pubky))

        ring.now += 1
        await assertEnding(.timedOut) { _ = try approval.outcome(of: link, pubky: ring.pubky) }
        XCTAssertNil(try ring.state())
    }

    @MainActor
    func testReturnThatIsTooLateOrForAnotherPubkyStartsAgainFromTheShop() async throws {
        for (name, ending) in [("x-success", PaykitRingShopApproval.Ending.timedOut), ("x-error", .timedOut), ("x-cancel", .cancelled)] {
            for isLate in [true, false] {
                let ring = FakeRing()
                let approval = ring.approval()
                try await approval.ask(link: shopTestAuthUrl(), pubky: ring.pubky, choice: choice)
                ring.now += isLate ? 300 : 0
                ring.isLinked = isLate

                XCTAssertEqual(try approval.receive(ring.returnLink(name))?.ending, ending, name)
                XCTAssertNil(try ring.state(), name)
                XCTAssertNil(approval.approvedLink, name)
            }
        }
    }

    @MainActor
    func testStartGoesOnOnlyWithWhatRingApproved() async throws {
        let steps: [(PaykitRingShopState.Step, PaykitRingShopApproval.Ending?, isKept: Bool)] = [
            (.approved, .approved, true), (.unconfirmed, .unconfirmed, true), (.waiting, nil, true), (.signingIn, .timedOut, false),
        ]
        for (step, ending, isKept) in steps {
            for isLate in [false, true] {
                let ring = FakeRing()
                try ring.save(.init(
                    link: shopTestAuthUrl(), pubky: ring.pubky, returnNonce: "n", expiresAt: ring.now + (isLate ? 0 : 1), choice: choice, step: step
                ))
                let approval = ring.approval()

                let resumed = await approval.resume()

                XCTAssertEqual(resumed?.ending, isLate ? nil : ending, step.rawValue)
                XCTAssertEqual(try ring.state() != nil, isKept && !isLate, step.rawValue)
                XCTAssertEqual(approval.approvedChoice(for: shopTestAuthUrl()), !isLate && isKept && step != .waiting ? choice : nil, step.rawValue)
            }
        }
    }

    /// The start goes on with the sign-in right after this, and then it is the shop's turn.
    @MainActor
    func testStartLeavesAShopWhoseSignInStillGoesOn() async throws {
        let ring = FakeRing()
        ring.isSigningIn = true
        try ring.save(.init(
            link: shopTestAuthUrl(), pubky: ring.pubky, returnNonce: "n", expiresAt: ring.now + 1, choice: choice, step: .signingIn
        ))
        let approval = ring.approval()

        let resumed = await approval.resume()

        XCTAssertNil(resumed)
        XCTAssertEqual(approval.signedIn()?.ending, .signedIn)
        XCTAssertEqual(approval.approvedPubky(for: shopTestAuthUrl()), ring.pubky)
    }

    /// Ring can answer in the moment the app locks. The sheet after the unlock goes on.
    @MainActor
    func testShopIsNextWhenTheSignInEndsRightAfterALock() async throws {
        let ring = FakeRing()
        let approval = ring.approval()

        do {
            try await approval.signIn(link: shopTestAuthUrl(), pubky: ring.pubky, choice: choice, isLockedSince: { true }) {}
            XCTFail("Expected the approval behind the lock to end")
        } catch is CancellationError {}

        XCTAssertEqual(approval.approvedChoice(for: shopTestAuthUrl()), choice)
        XCTAssertEqual(ring.opened, [])
    }

    @MainActor
    func testAnApprovalThatEndsLeavesAnotherShopsTurn() throws {
        let ring = FakeRing()
        try ring.save(.init(
            link: shopTestAuthUrl(), pubky: ring.pubky, returnNonce: "n", expiresAt: ring.now + 1, choice: choice, step: .signingIn
        ))
        let approval = ring.approval()

        approval.signInEnded(of: shopTestAuthUrl(shop: 8))
        XCTAssertNotNil(try ring.state())
        approval.signInEnded(of: shopTestAuthUrl())
        XCTAssertNil(try ring.state())
    }

    /// Only a relaunched Bitkit tells the user that the shop didn't get its turn after Bitkit's own approval.
    @MainActor
    func testLinkIsKeptWhileRingApprovesBitkitItself() async throws {
        let ring = FakeRing()
        let approval = ring.approval()
        for failure in [nil, CancellationError()] {
            do {
                try await approval.signIn(link: shopTestAuthUrl(), pubky: ring.pubky, choice: choice, isLockedSince: { false }) {
                    XCTAssertEqual(try ring.state()?.step, .signingIn)
                    let resumed = await approval.resume()
                    XCTAssertNil(resumed)
                    XCTAssertNotNil(try ring.state())
                    if let failure {
                        throw failure
                    }
                }
                XCTAssertNil(failure)
            } catch {
                XCTAssertTrue(error is CancellationError && failure != nil)
            }
            XCTAssertNil(try ring.state())
        }
        XCTAssertEqual(ring.opened, [])
    }

    /// The lock closes the sheet that waits, and Ring's return finishes Bitkit's own sign-in without it.
    @MainActor
    func testShopIsNextAfterALockEndedTheWaitForBitkitsOwnApproval() async throws {
        let link = shopTestAuthUrl()
        let endings: [(isLocked: Bool, isLate: Bool, PaykitRingShopApproval.Ending?)] = [
            (true, false, .signedIn), (true, true, .timedOut), (false, false, nil),
        ]
        for (isLocked, isLate, ending) in endings {
            let ring = FakeRing()
            let approval = ring.approval()
            do {
                try await approval.signIn(link: link, pubky: ring.pubky, choice: choice, isLockedSince: { isLocked }) {
                    throw CancellationError()
                }
                XCTFail("Expected the wait to end")
            } catch is CancellationError {}
            ring.now += isLate ? 300 : 0

            let next = approval.signedIn()

            XCTAssertEqual(next?.ending, ending)
            XCTAssertEqual(next?.link, ending.map { _ in link })
            // The sheet goes on by itself, and Ring gets the shop's link then.
            XCTAssertEqual(approval.approvedChoice(for: link), ending == .signedIn ? choice : nil)
            XCTAssertNil(try approval.outcome(of: link, pubky: ring.pubky))
            XCTAssertEqual(ring.opened, [])
        }
    }

    /// The user approved the shop with what they chose, so nothing else is shared for them.
    @MainActor
    func testTheUsersChoiceDoesntDependOnReadingItAgain() async throws {
        let ring = FakeRing()
        let approval = ring.approval()
        try await approval.ask(link: shopTestAuthUrl(), pubky: ring.pubky, choice: choice)
        _ = try approval.receive(ring.returnLink("x-success"))

        ring.canBeRead = false

        XCTAssertEqual(approval.approvedLink, shopTestAuthUrl())
        XCTAssertEqual(approval.approvedChoice(for: shopTestAuthUrl()), choice)
    }

    @MainActor
    func testLinkRingWouldntReturnFromIsRefusedBeforeRingApprovesBitkitItself() async throws {
        let ring = FakeRing()
        for end in ["&x-success=https%3A%2F%2Fshop.test", "#shop"] {
            var asksRing = false
            do {
                try await ring.approval().signIn(
                    link: shopTestAuthUrl() + end, pubky: ring.pubky, choice: choice, isLockedSince: { false }
                ) { asksRing = true }
                XCTFail("Expected \(end) to be refused")
            } catch {
                XCTAssertTrue(pubkyAuthEndsShopLink(error), end)
                XCTAssertEqual(pubkyAuthApprovalFailureDescription(error), t("pubky_auth__service_sign_in_again"), end)
            }
            XCTAssertFalse(asksRing, end)
            XCTAssertNil(try ring.state(), end)
        }
    }

    @MainActor
    private func assertEnding(_ ending: PaykitRingShopApproval.Ending, _ body: () async throws -> Void, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected \(ending)", line: line)
        } catch {
            XCTAssertEqual(error as? PaykitRingShopApproval.Ending, ending, line: line)
        }
    }
}

/// Pubky Ring on this phone and Bitkit's keychain. Another `approval()` of the same one is a relaunched Bitkit's.
@MainActor
final class FakeRing {
    /// The test identity's, which Ring manages.
    let pubky = "4bfmrcuwfq4ksqoupn6wcfxrh5enr1izdeyszmhfrntuf1mzoh5o"
    var opens = true
    var isLinked = true
    var isSigningIn = false
    var canBeRead = true
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var whileOpening: () throws -> Void = {}
    private(set) var opened: [URL] = []
    private var saved: Data?

    func approval() -> PaykitRingShopApproval {
        PaykitRingShopApproval(calls: .init(
            openRing: { self.open($0) },
            isLinked: { self.isLinked && PubkyPublicKeyFormat.matches($0, self.pubky) },
            isSigningIn: { self.isSigningIn && PubkyPublicKeyFormat.matches($0, self.pubky) },
            load: {
                guard self.canBeRead else { throw KeychainError.failedToLoad }
                return self.saved
            },
            save: { self.saved = $0 },
            delete: { self.saved = nil },
            now: { self.now }
        ))
    }

    func state() throws -> PaykitRingShopState? {
        try saved.map { try JSONDecoder().decode(PaykitRingShopState.self, from: $0) }
    }

    func save(_ state: PaykitRingShopState) throws {
        saved = try JSONEncoder().encode(state)
    }

    /// What Ring opens to return from the last request, with what it adds to an error.
    func returnLink(_ name: String, code: String? = nil) throws -> URL {
        let request = try XCTUnwrap(opened.last)
        let items = URLComponents(url: request, resolvingAgainstBaseURL: false)?.queryItems
        let link = try XCTUnwrap(items?.first { $0.name == name }?.value)
        return try XCTUnwrap(URL(string: link + (code.map { "&errorCode=\($0.replacingOccurrences(of: "/", with: "%2F"))" } ?? "")))
    }

    private func open(_ url: URL) -> Bool {
        XCTAssertNoThrow(try whileOpening())
        opened.append(url)
        return opens
    }
}
