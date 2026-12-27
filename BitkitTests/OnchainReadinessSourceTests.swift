@testable import Bitkit
import XCTest

@MainActor
final class OnchainReadinessSourceTests: XCTestCase {
    private func readiness(
        _ state: OnchainReadiness.State, syncedOnce: Bool = true, scanOwed: Bool = false, scanRunning: Bool = false,
        syncFailed: Bool = false, scanFailed: Bool = false
    ) -> OnchainReadiness {
        OnchainReadiness(
            state: state, syncedOnce: syncedOnce, scanOwed: scanOwed, scanRunning: scanRunning, lastSyncFailed: syncFailed, lastScanFailed: scanFailed
        )
    }

    private let catchingUp = t("wallet__onchain_catching_up") + "\n\n" + t("wallet__onchain_keep_open")

    func testEveryScreenLooksAsBeforeWhileNothingIsOwed() {
        let ready = OnchainReadinessSource().current
        XCTAssertEqual(ready, .ready)
        XCTAssertNil(ready.unavailableText)
        XCTAssertNil(ready.sendRefusal)
        XCTAssertNil(ready.cancelRefusal)
        XCTAssertNil(ready.maxSendNote)
        XCTAssertEqual(ready.refusal("refused"), "refused")
        XCTAssertFalse(ready.isSyncing)
        XCTAssertFalse(ready.keepsScreenAwake)
    }

    func testASendIsRefusedOnlyBeforeTheWalletWasCompleteOnce() {
        XCTAssertEqual(readiness(.catchingUp).sendRefusal, catchingUp)
        XCTAssertNil(readiness(.ready, scanOwed: true, scanRunning: true).sendRefusal)
        XCTAssertTrue(readiness(.catchingUp).keepsScreenAwake)
        XCTAssertFalse(readiness(.ready, scanOwed: true, scanRunning: true).keepsScreenAwake)
    }

    func testACancelIsAlsoRefusedWhileAScanRuns() {
        XCTAssertEqual(readiness(.catchingUp).cancelRefusal, catchingUp)
        XCTAssertNil(readiness(.ready, scanOwed: true).cancelRefusal)
        for state in [OnchainReadiness.State.ready, .catchingUp] {
            XCTAssertEqual(readiness(state, scanOwed: true, scanRunning: true).cancelRefusal, t("wallet__onchain_cancel_wait"))
        }
    }

    func testASendOfEverythingSaysThatMoreMayBeFoundOnlyWhileAScanIsOwed() {
        XCTAssertEqual(readiness(.ready, scanOwed: true).maxSendNote, t("wallet__send_max_still_scanning"))
        XCTAssertNil(readiness(.ready).maxSendNote)
        XCTAssertNil(readiness(.catchingUp, scanOwed: true).maxSendNote)
    }

    func testARefusalNamesTheScanOnlyWhileItRuns() {
        XCTAssertEqual(readiness(.ready, scanOwed: true, scanRunning: true).refusal("refused"), "refused\n\n" + t("wallet__onchain_keep_open"))
        XCTAssertEqual(readiness(.ready, scanOwed: true).refusal("refused"), "refused")
    }

    func testAWalletThatCannotBeOpenedSaysWhyOncePerLaunch() {
        let source = OnchainReadinessSource()
        XCTAssertNil(source.takeUnavailableNotice())
        source.current = readiness(.unavailable(.storage))
        XCTAssertEqual(source.takeUnavailableNotice(), t("wallet__onchain_unavailable_storage"))
        source.current = readiness(.catchingUp)
        source.current = readiness(.unavailable(.other))
        XCTAssertNil(source.takeUnavailableNotice())

        for cause in [OnchainReadiness.Unavailable.updateRequired, .otherWallet, .other] {
            XCTAssertEqual(readiness(.unavailable(cause)).unavailableText, t("wallet__onchain_unavailable"))
            XCTAssertEqual(readiness(.unavailable(cause)).sendRefusal, t("wallet__onchain_unavailable"))
        }
    }

    func testTheWaitForAnAddressEndsInAnErrorOnlyWhenNothingRunsThatMayBringIt() {
        XCTAssertEqual(readiness(.ready, scanOwed: true).addressWait, .loading)
        XCTAssertEqual(readiness(.ready, scanOwed: true, scanFailed: true).addressWait, .failed(t("wallet__refresh_error_msg")))
        XCTAssertEqual(readiness(.catchingUp, scanOwed: true, syncFailed: true).addressWait, .failed(t("wallet__refresh_error_msg")))
        XCTAssertEqual(readiness(.ready, scanOwed: true, scanRunning: true, scanFailed: true).addressWait, .loading)
        XCTAssertEqual(readiness(.unavailable(.storage)).addressWait, .failed(t("wallet__onchain_unavailable_storage")))
    }

    func testTheErrorsOfTheWalletHaveTheseTexts() {
        XCTAssertEqual(OnchainWalletScanOwed().localizedDescription, catchingUp)
        XCTAssertEqual(OnchainScanRunning().localizedDescription, t("wallet__onchain_cancel_wait"))
        XCTAssertEqual(OnchainError.of(OnchainWalletScanOwed())?.localizedDescription, catchingUp)
    }

    // MARK: - The shown address

    func testMoneyAtTheShownAddressIsToldOnlyWhileTheWalletListsNothing() async {
        let source = OnchainReadinessSource()
        var shown: [String] = []
        var asked: [UInt64] = []
        var received: [UInt64] = []
        source.requests.addressShown = { shown.append($0) }
        source.requests.watchAddress = { address, onBalance in
            XCTAssertEqual(address, "address")
            XCTAssertEqual(shown, ["address"], "stored before it can be paid")
            await onBalance(700)
        }
        source.requests.tellShown = { _, sats in
            asked.append(sats)
            return sats - 200
        }

        // The sync that follows lists it
        source.current = readiness(.ready, scanOwed: true)
        await source.watchShownAddress("address") { received.append($0) }
        XCTAssertEqual(asked, [])

        shown = []
        source.current = readiness(.ready, scanOwed: true, scanRunning: true)
        await source.watchShownAddress("address") { received.append($0) }
        XCTAssertEqual(received, [500])

        shown = []
        source.current = readiness(.catchingUp, syncedOnce: false)
        await source.watchShownAddress("address") { received.append($0) }
        XCTAssertEqual(received, [500, 500])

        // Told before, or listed
        shown = []
        source.requests.tellShown = { _, _ in 0 }
        await source.watchShownAddress("address") { received.append($0) }
        XCTAssertEqual(received, [500, 500])
    }
}
