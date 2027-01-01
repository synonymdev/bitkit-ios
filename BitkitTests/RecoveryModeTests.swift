@testable import Bitkit
import XCTest

@MainActor
final class RecoveryModeTests: XCTestCase {
    private func makeGate(_ recovery: RecoveryMode, hasPendingRestore: @escaping () -> Bool = { false }) -> SparkStartGate {
        SparkStartGate(
            recovery: recovery,
            wipe: WipeCoordinator(store: FakePinLockoutStore(), makeExecutor: { nil }, retryDelays: []),
            profile: PubkyProfileManager(),
            hasPendingRestore: hasPendingRestore
        )
    }

    func testTheScreenShowsAtOnceAndBothWalletsStop() async {
        var stopped: Set<String> = []
        let recovery = RecoveryMode(stopSavings: { stopped.insert("savings") }, stopSpark: { stopped.insert("spark") })

        let stop = recovery.show()
        XCTAssertTrue(recovery.isShown)
        XCTAssertEqual(stopped, [])
        await stop.value
        XCTAssertEqual(stopped, ["savings", "spark"])
    }

    /// The gate is set once at launch and the recovery screen opens later.
    func testSparkDoesNotStartOnceTheRecoveryScreenShows() async throws {
        let spark = SparkManager.shared
        try XCTSkipUnless(spark.isSupported)
        let mayStart = spark.mayStart
        defer { spark.mayStart = mayStart }
        let recovery = RecoveryMode(stopSavings: {}, stopSpark: {})
        makeGate(recovery).connect(to: spark)
        XCTAssertTrue(spark.mayStart())

        await recovery.show().value
        XCTAssertFalse(spark.mayStart())
        await spark.start(walletIndex: 97)
        XCTAssertTrue(spark.hasStartFailed)
        XCTAssertFalse(spark.isReady)
    }

    func testTheGateReadsAPendingRestoreEachTime() {
        var isPending = true
        let gate = makeGate(RecoveryMode(stopSavings: {}, stopSpark: {})) { isPending }
        XCTAssertFalse(gate.isOpen)
        isPending = false
        XCTAssertTrue(gate.isOpen)
    }
}
