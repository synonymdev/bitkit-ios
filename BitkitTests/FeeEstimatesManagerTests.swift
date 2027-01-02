@testable import Bitkit
import BitkitCore
import XCTest

@MainActor
final class FeeEstimatesManagerTests: XCTestCase {
    private struct FetchError: Error {}

    private var fetches: [Bool] = []
    private var failures = 0
    private var fetchDelay = Duration.zero
    /// How long, in seconds, a fetch takes by the manager's clock.
    private var fetchTime: TimeInterval = 0
    private var date = Date(timeIntervalSince1970: 1_800_000_000)

    private lazy var manager = FeeEstimatesManager(
        fetch: { [unowned self] refresh in
            fetches.append(refresh)
            let count = UInt32(fetches.count)
            try await Task.sleep(for: fetchDelay)
            date += fetchTime
            if failures > 0 {
                failures -= 1
                throw FetchError()
            }
            return FeeRates(fast: count, mid: count, slow: count)
        },
        now: { [unowned self] in date }
    )

    override func setUp() {
        super.setUp()
        snapshotAppDefaultsDomain()
        manager.devOverrideFeeEstimates = false
    }

    func testRatesPreparedForAPaymentAnswerItsRefreshAndNoOther() async throws {
        fetchDelay = .milliseconds(200)
        manager.prepareRefresh()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fetches, [true], "Asked for at once")

        let prepared = await manager.getEstimates(refresh: true)
        XCTAssertEqual(prepared?.mid, 1, "Also while they are on their way")
        XCTAssertEqual(fetches, [true])
        XCTAssertEqual(manager.estimates?.mid, 1)

        let next = await manager.getEstimates(refresh: true)
        XCTAssertEqual(next?.mid, 2)
    }

    func testRatesPreparedForAPaymentThatNeverOpenedAreNotUsedLater() async throws {
        manager.prepareRefresh()
        for _ in 0 ..< 100 where manager.estimates == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        date += 11

        let rates = await manager.getEstimates(refresh: true)

        XCTAssertEqual(rates?.mid, 2)
        XCTAssertEqual(fetches, [true, true])
    }

    /// The phone can be back online by the time a payment opens.
    func testPreparedRatesThatFailedAreAskedForOnceMore() async {
        failures = 1
        manager.prepareRefresh()

        let rates = await manager.getEstimates(refresh: true)
        XCTAssertEqual(rates?.mid, 2)
        XCTAssertEqual(fetches, [true, true])

        failures = 2
        manager.prepareRefresh()
        let failed = await manager.getEstimates(refresh: true)
        XCTAssertNil(failed, "The kept rates are read then")
        XCTAssertEqual(fetches, [true, true, true, true])
    }

    /// Asking a server that doesn't answer once more would only wait for its time limit twice.
    func testPreparedRatesThatRanIntoTheirTimeLimitAreNotAskedForAgain() async {
        failures = 1
        fetchDelay = .milliseconds(50)
        fetchTime = 30
        manager.prepareRefresh()

        let rates = await manager.getEstimates(refresh: true)
        XCTAssertNil(rates, "The kept rates are read then")
        XCTAssertEqual(fetches, [true])

        let next = await manager.getEstimates(refresh: true)
        XCTAssertEqual(next?.mid, 2, "A later refresh asks again")
    }
}
