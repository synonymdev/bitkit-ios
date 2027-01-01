@testable import Bitkit
import XCTest

final class AppStatusHelperTests: XCTestCase {
    private struct StartFailure: Error {}

    private func bitcoinNodeStatus(
        _ state: NodeLifecycleState, isOnline: Bool = true, hasReachedElectrum: Bool, savings: OnchainReadiness = .ready
    ) -> HealthStatus {
        AppStatusHelper.bitcoinNodeStatus(isOnline: isOnline, nodeState: state, hasReachedElectrum: hasReachedElectrum, savings: savings)
    }

    func testAFailedLastSyncOfSavingsIsAnError() {
        var savings = OnchainReadiness.ready
        savings.lastSyncFailed = true
        for state in [NodeLifecycleState.running, .starting, .initializing, .stopped, .errorStarting(cause: StartFailure())] {
            XCTAssertEqual(bitcoinNodeStatus(state, hasReachedElectrum: true, savings: savings), .error)
            XCTAssertEqual(bitcoinNodeStatus(state, hasReachedElectrum: false, savings: savings), .error)
        }
        // Savings that cannot be used say nothing about the server
        savings.state = .unavailable(.other)
        XCTAssertEqual(bitcoinNodeStatus(.running, hasReachedElectrum: true, savings: savings), .ready)
        XCTAssertEqual(bitcoinNodeStatus(.running, hasReachedElectrum: true, savings: OnchainReadiness()), .ready)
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

    func testBitcoinNodeIsNotConnectingWhileTheNodeIsBuiltAgainstAServerItReachedBefore() {
        XCTAssertEqual(bitcoinNodeStatus(.starting, hasReachedElectrum: true), .ready)
        XCTAssertEqual(bitcoinNodeStatus(.initializing, hasReachedElectrum: true), .ready)
    }

    func testBitcoinNodeIsConnectingWhileTheNodeStartsAgainstAServerItHasNotReached() {
        XCTAssertEqual(bitcoinNodeStatus(.starting, hasReachedElectrum: false), .pending)
        XCTAssertEqual(bitcoinNodeStatus(.initializing, hasReachedElectrum: false), .pending)
    }

    func testBitcoinNodeShowsAFailedStartAsAnErrorWhateverItReachedBefore() {
        for hasReachedElectrum in [true, false] {
            XCTAssertEqual(bitcoinNodeStatus(.errorStarting(cause: StartFailure()), hasReachedElectrum: hasReachedElectrum), .error)
        }
    }

    func testBitcoinNodeIsReadyWhileTheNodeRunsAndPendingWhileItIsStopped() {
        for hasReachedElectrum in [true, false] {
            XCTAssertEqual(bitcoinNodeStatus(.running, hasReachedElectrum: hasReachedElectrum), .ready)
            XCTAssertEqual(bitcoinNodeStatus(.stopping, hasReachedElectrum: hasReachedElectrum), .pending)
            XCTAssertEqual(bitcoinNodeStatus(.stopped, hasReachedElectrum: hasReachedElectrum), .pending)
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
        let states: [NodeLifecycleState] = [.running, .starting, .initializing, .stopping, .stopped, .errorStarting(cause: StartFailure())]
        for state in states {
            XCTAssertEqual(bitcoinNodeStatus(state, isOnline: false, hasReachedElectrum: true), .error, "\(state)")
        }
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

    func testChannelsStatusIsReadyThroughSparkWhenNoChannelIsUsable() {
        let status = AppStatusHelper.channelsStatus(isOnline: true, hasUsableChannels: false, hasChannels: true, isSparkUsable: true)
        XCTAssertEqual(status, .ready)
        XCTAssertTrue(AppStatusHelper.isLightningViaSpark(isOnline: true, hasUsableChannels: false, isSparkUsable: true))
    }

    func testChannelsStatusIsOpenWhenAChannelIsUsableBesideSpark() {
        let status = AppStatusHelper.channelsStatus(isOnline: true, hasUsableChannels: true, hasChannels: true, isSparkUsable: true)
        XCTAssertEqual(status, .ready)
        XCTAssertFalse(AppStatusHelper.isLightningViaSpark(isOnline: true, hasUsableChannels: true, isSparkUsable: true))
    }

    func testChannelsStatusIsErrorWhenNeitherAChannelNorSparkCanPay() {
        let status = AppStatusHelper.channelsStatus(isOnline: true, hasUsableChannels: false, hasChannels: false, isSparkUsable: false)
        XCTAssertEqual(status, .error)
        XCTAssertFalse(AppStatusHelper.isLightningViaSpark(isOnline: true, hasUsableChannels: false, isSparkUsable: false))
    }

    func testChannelsStatusIsErrorOfflineEvenWithSpark() {
        let status = AppStatusHelper.channelsStatus(isOnline: false, hasUsableChannels: false, hasChannels: false, isSparkUsable: true)
        XCTAssertEqual(status, .error)
        XCTAssertFalse(AppStatusHelper.isLightningViaSpark(isOnline: false, hasUsableChannels: false, isSparkUsable: true))
    }

    func testCombinedStatusCountsSpark() {
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, .ready]), .ready)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, nil]), .ready)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, .pending]), .pending)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .pending, .error]), .error)
    }

    func testSparkCannotPayDuringAnEmergencyExit() {
        XCTAssertTrue(AppStatusHelper.canSparkPay(isReady: true, isExiting: false))
        XCTAssertFalse(AppStatusHelper.canSparkPay(isReady: true, isExiting: true))
        XCTAssertFalse(AppStatusHelper.canSparkPay(isReady: false, isExiting: false))
    }

    // MARK: - Header

    private func headerStatus(
        isOnline: Bool = true, savings: OnchainReadiness = .ready, spark: HealthStatus? = .ready, hasSynced: Bool
    ) -> HealthStatus {
        AppStatusHelper.headerStatus(
            internet: isOnline ? .ready : .error,
            savings: bitcoinNodeStatus(.running, isOnline: isOnline, hasReachedElectrum: true, savings: savings),
            spark: spark, hasSynced: hasSynced
        )
    }

    func testTheHeaderHoldsAnErrorOfSavingsBackUntilTheFirstSyncAndAppStatusDoesNot() {
        var failed = OnchainReadiness()
        failed.lastSyncFailed = true
        XCTAssertEqual(bitcoinNodeStatus(.running, hasReachedElectrum: true, savings: failed), .error, "The row of App Status")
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
