@testable import Bitkit
import XCTest

/// The rules of the screens that read `OnchainReadiness`.
@MainActor
final class OnchainReadinessScreensTests: XCTestCase {
    private func drawn(
        _ address: String = "address", tab: ReceiveQr.ReceiveTab = .savings, isShown: Bool = true, isCovered: Bool = false, isActive: Bool = true,
        showsRequest: Bool = true, isWaiting: Bool = false
    ) -> String? {
        ReceiveQr.drawnOnchainAddress(
            address, tab: tab, isShown: isShown, isCovered: isCovered, isActive: isActive, showsRequest: showsRequest, isWaiting: isWaiting
        )
    }

    func testOnlyAnAddressOnTheScreenHoldsTheScanBackAndIsWatched() {
        XCTAssertEqual(drawn(), "address")
        XCTAssertEqual(drawn(tab: .unified), "address")
        for tab in [ReceiveQr.ReceiveTab.spending, .hardware, .usdt] {
            XCTAssertNil(drawn(tab: tab))
        }
        XCTAssertNil(drawn(""))
        XCTAssertNil(drawn(isShown: false))
        XCTAssertNil(drawn(isCovered: true))
        XCTAssertNil(drawn(isActive: false))
        XCTAssertNil(drawn(showsRequest: false))
        XCTAssertNil(drawn(isWaiting: true), "a screen that waits for the scan must not hold it back")
    }

    func testTheEndOfAScanOrAnImportAsksForTheAddressAgain() {
        let owed = OnchainReadiness(state: .ready, scanOwed: true, scanRunning: true, importOwed: true)
        var current = owed
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: owed, to: current))
        current.lastSyncAt = Date()
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: owed, to: current))
        current.importOwed = false
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: owed, to: current))
        current = owed
        current.scanOwed = false
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: owed, to: current))
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: current, to: owed))
        current = owed
        current.isOpen = true
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: owed, to: current))
        XCTAssertFalse(ReceiveQr.mayBringAddress(from: current, to: owed))
        // A sync that only an index owed
        var synced = OnchainReadiness.ready
        synced.syncOwed = true
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: synced, to: .ready))
    }

    func testARefusedRetryNeverSaysThatNothingWasSent() {
        let scanning = OnchainReadiness(state: .ready, scanOwed: true, scanRunning: true)
        let refused = OnchainSendAttemptError.preDispatch(OnchainSendCandidateUnavailable())
        XCTAssertEqual(SendPendingScreen.retryRefusalText(refused, readiness: .ready), t("wallet__send_retry_not_sent"))
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(refused, readiness: scanning),
            t("wallet__send_retry_not_sent") + "\n\n" + t("wallet__onchain_keep_open")
        )
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(OnchainSendAttemptError.retryConstruction, readiness: scanning),
            t("wallet__onchain_retry_construction") + "\n\n" + t("wallet__onchain_keep_open")
        )
        // As before
        XCTAssertEqual(
            SendPendingScreen.retryRefusalText(OnchainSendAttemptError.retryConstruction, readiness: .ready), t("wallet__onchain_retry_construction")
        )
        XCTAssertEqual(SendPendingScreen.retryRefusalText(OnchainError(.connection), readiness: .ready), t("wallet__onchain_retry_unavailable"))
        let catchingUp = OnchainReadiness(state: .catchingUp)
        XCTAssertEqual(SendPendingScreen.retryRefusalText(refused, readiness: catchingUp), catchingUp.sendRefusal)
    }

    func testOnlyAPaymentFromTheAppsOwnSavingsWaitsForThem() {
        func spends(_ type: WalletType = .onchain, hardware: Bool = false, usdt: Bool = false, routed: Bool = false) -> Bool {
            SendConfirmationView.spendsSavings(walletType: type, isHardwarePayment: hardware, usesUsdt: usdt, isRouted: routed)
        }
        XCTAssertTrue(spends())
        XCTAssertFalse(spends(.lightning))
        XCTAssertFalse(spends(hardware: true))
        XCTAssertFalse(spends(usdt: true))
        XCTAssertFalse(spends(routed: true))
    }

    func testTheMaximumIsCalculatedAgainWhenSavingsAreReady() {
        var maximum = SavingsMaximum()
        XCTAssertFalse(maximum.refusalChanged(isRefused: false), "the screen opened with savings ready")
        XCTAssertEqual(maximum.available(balanceSats: 1000), 1000)
        maximum.calculated(900)
        XCTAssertEqual(maximum.available(balanceSats: 1000), 900)

        XCTAssertFalse(maximum.refusalChanged(isRefused: true))
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0)
        maximum.calculated(900)
        XCTAssertTrue(maximum.refusalChanged(isRefused: false))
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0, "neither the old maximum nor the balance without the fee")
        maximum.calculated(nil)
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0)
        maximum.calculated(4900)
        XCTAssertEqual(maximum.available(balanceSats: 5000), 4900)
        XCTAssertFalse(maximum.refusalChanged(isRefused: false))
    }

    func testWithoutAFeeRateTheBalanceStandsInSoThatContinueCanLoadIt() {
        var maximum = SavingsMaximum()
        _ = maximum.refusalChanged(isRefused: true)
        maximum.rateIsMissing()
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0, "savings are still refused")
        XCTAssertTrue(maximum.refusalChanged(isRefused: false))
        XCTAssertEqual(maximum.available(balanceSats: 5000), 0)
        maximum.rateIsMissing()
        XCTAssertEqual(maximum.available(balanceSats: 5000), 5000)
        maximum.calculated(4900)
        XCTAssertEqual(maximum.available(balanceSats: 5000), 4900)
    }

    func testTheScreenStaysOnUntilTheLastViewLetsItGo() {
        var isOn: [Bool] = []
        let awake = ScreenAwake { isOn.append($0) }
        let first = UUID(), second = UUID()
        awake.set(first, true)
        awake.set(second, true)
        awake.set(first, false)
        awake.set(first, false)
        awake.set(second, false)
        XCTAssertEqual(isOn, [true, true, true, true, false])
    }
}
