@testable import Bitkit
import XCTest

final class AppStatusHelperTests: XCTestCase {
    private func bitcoinNodeStatus(
        isOnline: Bool = true, hasReachedElectrum: Bool, savings: OnchainReadiness = .ready
    ) -> HealthStatus {
        AppStatusHelper.bitcoinNodeStatus(isOnline: isOnline, hasReachedElectrum: hasReachedElectrum, savings: savings)
    }

    func testAFailedLastSyncOfSavingsIsAnError() {
        var savings = OnchainReadiness.ready
        savings.lastSyncFailed = true
        for hasReached in [true, false] {
            XCTAssertEqual(bitcoinNodeStatus(hasReachedElectrum: hasReached, savings: savings), .error)
        }
        var closed = OnchainReadiness.ready
        closed.state = .unavailable(.other)
        XCTAssertEqual(bitcoinNodeStatus(hasReachedElectrum: true, savings: closed), .error)
    }

    @MainActor
    func testTheServerScreenSaysConnectedAsAppStatusDoes() {
        var failed = OnchainReadiness.ready
        failed.lastSyncFailed = true
        var closed = failed
        closed.state = .unavailable(.storage)
        for (savings, expected) in [(OnchainReadiness.ready, true), (OnchainReadiness(), true), (failed, false), (closed, true)] {
            XCTAssertEqual(SettingsViewModel.isElectrumConnected(isNodeRunning: true, savings: savings), expected)
            XCTAssertFalse(SettingsViewModel.isElectrumConnected(isNodeRunning: false, savings: savings))
        }
    }

    func testTheReachedElectrumServerIsForgottenWhenTheServerChangesOrIsCleared() throws {
        let suiteName = "AppStatusHelperTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let service = ElectrumConfigService(defaults: defaults)
        XCTAssertFalse(service.hasReachedCurrentServer)

        service.markServerReached(service.getCurrentServer().fullUrl)
        XCTAssertTrue(service.hasReachedCurrentServer)

        service.saveServerConfig(ElectrumServer(host: "electrum.example.com", port: 50002, protocolType: .ssl))
        XCTAssertFalse(service.hasReachedCurrentServer, "Another server has not been reached yet")

        service.markServerReached(service.getCurrentServer().fullUrl)
        service.clearReachedServer()
        XCTAssertFalse(service.hasReachedCurrentServer)
    }

    func testBitcoinNodeIsAnErrorOfflineInEveryState() {
        for savings in [OnchainReadiness.ready, OnchainReadiness()] {
            XCTAssertEqual(bitcoinNodeStatus(isOnline: false, hasReachedElectrum: true, savings: savings), .error)
        }
    }

    func testBitcoinNodeWaitsForTheFirstSyncOnlyAgainstAServerItHasNotReached() {
        var savings = OnchainReadiness()
        XCTAssertEqual(bitcoinNodeStatus(hasReachedElectrum: false, savings: savings), .pending)
        XCTAssertEqual(bitcoinNodeStatus(hasReachedElectrum: true, savings: savings), .ready)
        savings.lastSyncAt = Date()
        XCTAssertEqual(bitcoinNodeStatus(hasReachedElectrum: false, savings: savings), .ready)
    }

    func testLightningFollowsSparkExceptDuringAForceTransfer() {
        for status in [HealthStatus.ready, .pending, .error] {
            XCTAssertEqual(AppStatusHelper.lightningStatus(sparkStatus: status, isExiting: false), status)
            XCTAssertEqual(AppStatusHelper.lightningStatus(sparkStatus: status, isExiting: true), .error)
        }
        XCTAssertEqual(AppStatusHelper.lightningStatus(sparkStatus: nil, isExiting: false), .error, "Spark is not supported")
    }

    func testSparkStatusIsNilWhenSparkIsUnsupported() {
        XCTAssertNil(AppStatusHelper.sparkStatus(isOnline: true, isSupported: false, isReady: true, hasStartFailed: false))
    }

    func testSparkStatusMapsToReadyPendingAndError() {
        XCTAssertEqual(AppStatusHelper.sparkStatus(isOnline: true, isSupported: true, isReady: true, hasStartFailed: false), .ready)
        XCTAssertEqual(AppStatusHelper.sparkStatus(isOnline: true, isSupported: true, isReady: false, hasStartFailed: false), .pending)
        XCTAssertEqual(AppStatusHelper.sparkStatus(isOnline: false, isSupported: true, isReady: true, hasStartFailed: false), .error)
    }

    func testSparkStatusIsErrorWhenItsStartFailed() {
        XCTAssertEqual(AppStatusHelper.sparkStatus(isOnline: true, isSupported: true, isReady: false, hasStartFailed: true), .error)
    }

    func testSparkDetailOpensOfflineOnceSparkHasReadItsState() {
        let offline = AppStatusHelper.sparkStatus(isOnline: false, isSupported: true, isReady: true, hasStartFailed: false)
        XCTAssertEqual(offline, .error)
        XCTAssertTrue(AppStatusHelper.opensSparkDetail(status: .error, isReady: true))
        XCTAssertTrue(AppStatusHelper.opensSparkDetail(status: .ready, isReady: true))
        XCTAssertFalse(AppStatusHelper.opensSparkDetail(status: .pending, isReady: false))
        XCTAssertFalse(AppStatusHelper.opensSparkDetail(status: .error, isReady: false))
    }

    func testCombinedStatusCountsSpark() {
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, .ready]), .ready)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, nil]), .ready)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, .pending]), .pending)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .pending, .error]), .error)
    }

    // MARK: - Header

    private func headerStatus(
        isOnline: Bool = true, savings: OnchainReadiness = .ready, spark: HealthStatus? = .ready, hasSynced: Bool
    ) -> HealthStatus {
        AppStatusHelper.headerStatus(
            internet: isOnline ? .ready : .error,
            savings: bitcoinNodeStatus(isOnline: isOnline, hasReachedElectrum: true, savings: savings),
            spark: spark, hasSynced: hasSynced
        )
    }

    func testTheHeaderHoldsAnErrorOfSavingsBackUntilTheFirstSyncAndAppStatusDoesNot() {
        var failed = OnchainReadiness()
        failed.lastSyncFailed = true
        XCTAssertEqual(bitcoinNodeStatus(hasReachedElectrum: true, savings: failed), .error, "The row of App Status")
        XCTAssertEqual(headerStatus(savings: failed, hasSynced: false), .ready)
        XCTAssertEqual(headerStatus(savings: failed, spark: nil, hasSynced: false), .ready)
        XCTAssertEqual(headerStatus(savings: failed, spark: .pending, hasSynced: false), .pending, "Spark still connects")
        XCTAssertEqual(headerStatus(savings: failed, spark: .error, hasSynced: false), .error, "Spark failed too")
        XCTAssertEqual(headerStatus(savings: failed, hasSynced: true), .error)
    }

    func testTheHeaderShowsOfflineAndSparkAtOnce() {
        for hasSynced in [false, true] {
            XCTAssertEqual(headerStatus(isOnline: false, hasSynced: hasSynced), .error)
            XCTAssertEqual(headerStatus(spark: .error, hasSynced: hasSynced), .error)
            XCTAssertEqual(headerStatus(spark: .pending, hasSynced: hasSynced), .pending)
            XCTAssertEqual(headerStatus(hasSynced: hasSynced), .ready)
        }
    }
}
