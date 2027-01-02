@testable import Bitkit
import LDKNode
import os
import XCTest

final class PubkySwapsRouteServiceTests: XCTestCase {
    private let provider = "pubky" + String(repeating: "a", count: 52)
    private let contact = String(repeating: "b", count: 52)

    func testCandidatesPutConfiguredProvidersFirstAndAskEachKeyOnce() {
        let providerContact = String(provider.dropFirst("pubky".count))
        XCTAssertEqual(
            PubkySwapsRouteService.candidates(contacts: [contact, providerContact, contact], providers: [provider]),
            [provider, contact]
        )
    }

    func testTheReviewedFeeHoldsTheHoldInvoicesRoutingAndItsSendGetsWhatTheSwapLeaves() {
        // 1,000 sats delivered for a 1,100-sat hold: 100 for the swap, at most 61 to route the hold.
        let reviewed = PubkySwapsRouteService.reviewedFeeSats(sats: 1000, debitSats: 1100)
        XCTAssertEqual(reviewed, 161)
        XCTAssertEqual(PubkySwapsRouteService.routeParameters(maxFeeSats: reviewed - 100).maxTotalRoutingFeeMsat, 61000)
        XCTAssertEqual(PubkySwapsRouteService.routeParameters(maxFeeSats: .max).maxTotalRoutingFeeMsat, UInt64.max / 1000 * 1000)
    }

    func testAWipeOrSignOutCancelsTheSwapPollingAndWaitsForIt() async {
        let ended = expectation(description: "the polling ended")
        PubkySwapsRouteService.inBackground {
            try? await Task.sleep(for: .seconds(3600))
            XCTAssertTrue(Task.isCancelled)
            ended.fulfill()
        }

        await PubkySwapsRouteService.stopBackgroundWork()

        await fulfillment(of: [ended], timeout: 0)
    }

    func testAWipeOrSignOutWaitsForARegisteredCallAndRefusesANewOne() async throws {
        let (release, open) = AsyncStream<Void>.makeStream()
        let started = expectation(description: "the call runs")
        let ended = OSAllocatedUnfairLock(initialState: false)
        let call = Task {
            try await PubkySwapsRouteService.registered {
                started.fulfill()
                for await _ in release {}
                ended.withLock { $0 = true }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        let stop = Task {
            await PubkySwapsRouteService.stopBackgroundWork()
            return ended.withLock { $0 }
        }

        var isRefused = false
        for _ in 0 ..< 500 where !isRefused {
            do {
                try await PubkySwapsRouteService.registered {}
                try await Task.sleep(for: .milliseconds(10))
            } catch is CancellationError {
                isRefused = true
            }
        }
        open.finish()

        XCTAssertTrue(isRefused, "No call starts while a stop is under way")
        try await call.value
        let hadEnded = await stop.value
        XCTAssertTrue(hadEnded, "The stop waited for the call")
    }

    func testAStopAlsoEndsWorkStartedWhileItRanAndRefusesNewWorkUntilItEnds() async {
        let ended = expectation(description: "the follow-up ended")
        PubkySwapsRouteService.inBackground {
            try? await Task.sleep(for: .seconds(3600))
            // Started as the first work ends, as a claim wait's background advance is.
            let started = PubkySwapsRouteService.inBackground { ended.fulfill() }
            XCTAssertFalse(started, "No work starts while a stop is under way")
            ended.fulfill()
        }

        await PubkySwapsRouteService.stopBackgroundWork()

        await fulfillment(of: [ended], timeout: 0)
        let startedAfter = PubkySwapsRouteService.inBackground {}
        XCTAssertTrue(startedAfter, "Work starts again once the stop ended")
    }
}
