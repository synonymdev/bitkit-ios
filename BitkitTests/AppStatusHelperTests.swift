@testable import Bitkit
import XCTest

final class AppStatusHelperTests: XCTestCase {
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
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, .ready, .ready]), .ready)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, .ready, nil]), .ready)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .ready, .ready, .pending]), .pending)
        XCTAssertEqual(AppStatusHelper.combinedStatus(of: [.ready, .pending, .ready, .error]), .error)
    }

    func testSparkCannotPayDuringAnEmergencyExit() {
        XCTAssertTrue(AppStatusHelper.canSparkPay(isReady: true, isExiting: false))
        XCTAssertFalse(AppStatusHelper.canSparkPay(isReady: true, isExiting: true))
        XCTAssertFalse(AppStatusHelper.canSparkPay(isReady: false, isExiting: false))
    }
}
