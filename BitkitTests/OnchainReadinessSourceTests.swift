@testable import Bitkit
import BitkitCore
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

    func testNothingIsKnownBeforeTheWalletIsLookedAt() {
        XCTAssertEqual(OnchainReadinessSource().current, OnchainReadiness())
    }

    func testEveryScreenLooksAsBeforeWhileNothingIsOwed() {
        let ready = OnchainReadiness.ready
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

    func testAFailedTryIsNotCalledSyncing() {
        let failed = t("wallet__onchain_abandon_sync")
        var offline = readiness(.catchingUp)
        offline.isOffline = true
        for tried in [readiness(.catchingUp, syncFailed: true), readiness(.catchingUp, scanFailed: true), offline] {
            XCTAssertTrue(tried.hasFailedToCatchUp)
            XCTAssertEqual([tried.sendRefusal, tried.shownRefusal, tried.shortRefusal], [failed, failed, failed])
        }
        XCTAssertEqual(readiness(.catchingUp, scanRunning: true, syncFailed: true).shownRefusal, catchingUp, "a scan goes on")
        XCTAssertNil(readiness(.ready, syncFailed: true).shownRefusal, "a wallet that was complete once can send")
    }

    func testAWalletThatOpensRefusesASendAndSaysNothingByItself() {
        let opening = OnchainReadiness()
        XCTAssertEqual(opening.state, .opening)
        XCTAssertEqual(opening.sendRefusal, catchingUp)
        XCTAssertNil(opening.shownRefusal)
        XCTAssertEqual(readiness(.catchingUp).shownRefusal, catchingUp)
        XCTAssertNil(opening.unavailableText)
        XCTAssertFalse(opening.isSyncing)
        XCTAssertFalse(opening.keepsScreenAwake)
        XCTAssertFalse(opening.syncedOnce)
        XCTAssertEqual(opening.addressWait(), .loading)
    }

    /// Address types without money are switched off once the history is complete.
    func testTheHistoryIsCompleteOnlyOnceAnOpenWalletOwesNothing() {
        XCTAssertTrue(OnchainReadiness.ready.isHistoryComplete)
        XCTAssertFalse(OnchainReadiness().isHistoryComplete, "owing nothing is no knowledge before the first look")
        var changes: [String: (inout OnchainReadiness) -> Void] = [:]
        changes["closed"] = { $0.isOpen = false }
        changes["opening"] = { $0.state = .opening }
        changes["catching up"] = { $0.state = .catchingUp }
        changes["unavailable"] = { $0.state = .unavailable(.other) }
        changes["never synced"] = { $0.syncedOnce = false }
        changes["scan owed"] = { $0.scanOwed = true }
        for (name, change) in changes {
            var readiness = OnchainReadiness.ready
            change(&readiness)
            XCTAssertFalse(readiness.isHistoryComplete, name)
        }
        // The scan found what was paid. An import that can never be read would leave every type on for good
        var importing = OnchainReadiness.ready
        importing.importOwed = true
        XCTAssertTrue(importing.isHistoryComplete)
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
        XCTAssertEqual(readiness(.ready, scanOwed: true).addressWait(), .loading)
        XCTAssertEqual(readiness(.ready, scanOwed: true, scanFailed: true).addressWait(), .failed(t("wallet__refresh_error_msg")))
        XCTAssertEqual(readiness(.catchingUp, scanOwed: true, syncFailed: true).addressWait(), .failed(t("wallet__refresh_error_msg")))
        XCTAssertEqual(readiness(.ready, scanOwed: true, scanRunning: true, scanFailed: true).addressWait(), .loading)
        XCTAssertEqual(readiness(.unavailable(.storage)).addressWait(), .failed(t("wallet__onchain_unavailable_storage")))
        XCTAssertEqual(OnchainReadiness.ready.addressWait(isUnreadable: true), .failed(t("wallet__refresh_error_msg")))
    }

    func testOfflineTheWaitForAnAddressIsAnErrorUnlessAScanStillRuns() {
        var offline = readiness(.catchingUp, syncedOnce: false)
        offline.isOffline = true
        XCTAssertEqual(offline.addressWait(), .failed(t("other__connection_issue_explain")))
        offline.scanRunning = true
        XCTAssertEqual(offline.addressWait(), .loading)
    }

    func testAMissingAddressIsNoFailureOfReceive() {
        for error in [OnchainWalletScanOwed(), OnchainWalletNotOpen(), OnchainError(.notReady, underlying: OnchainWalletNotOpen())] as [Error] {
            XCTAssertEqual(MissingReceiveAddress(error), .wait)
        }
        XCTAssertEqual(MissingReceiveAddress(OnchainReservedIndexesUnreadable()), .unreadable)
        XCTAssertNil(MissingReceiveAddress(OnchainWalletError.Connection(reason: "")))
        XCTAssertNil(MissingReceiveAddress(CancellationError()))
    }

    func testSavingsThatAreNotReadyAreNeverCalledInsufficientAndATryOpensThemAgain() async {
        let source = OnchainReadinessSource()
        var retries = 0
        source.requests.retry = { retries += 1 }
        source.current = .ready
        XCTAssertEqual(source.insufficientSavings("too little").title, t("other__pay_insufficient_savings"))
        XCTAssertEqual(source.insufficientSavings("too little").description, "too little")
        source.current = readiness(.catchingUp)
        XCTAssertEqual(source.insufficientSavings("too little").title, t("wallet__savings__title"))
        XCTAssertEqual(source.insufficientSavings("too little").description, catchingUp)
        source.current = readiness(.unavailable(.storage))
        XCTAssertEqual(source.insufficientSavings("too little").description, t("wallet__onchain_unavailable_storage"))
        for _ in 0 ..< 1000 where retries == 0 {
            await Task.yield()
        }
        XCTAssertEqual(retries, 1)
    }

    func testARefusedTransferSaysWhyAndAnyOtherErrorKeepsItsText() {
        let notReady = OnchainError(.notReady, underlying: OnchainWalletScanOwed())
        for error in [OnchainWalletScanOwed(), notReady, OnchainSendAttemptError.preDispatch(notReady)] as [Error] {
            XCTAssertEqual(OnchainReadiness.refusalText(of: error), catchingUp)
        }
        XCTAssertEqual(OnchainReadiness.refusalText(of: OnchainWalletNotOpen()), t("wallet__onchain_unavailable"))
        XCTAssertNil(OnchainReadiness.refusalText(of: OnchainError(.connection)))
        XCTAssertNil(OnchainReadiness.refusalText(of: OnchainSendAttemptError.unresolved))
    }

    func testTheErrorsOfTheWalletHaveTheseTexts() {
        XCTAssertEqual(OnchainWalletScanOwed(refusesSends: false).localizedDescription, t("wallet__onchain_keep_open"))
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

        shown = []
        source.current = readiness(.ready, scanOwed: true)
        source.requests.isSyncLong = { true }
        await source.watchShownAddress("address") { received.append($0) }
        XCTAssertEqual(received, [500, 500, 500])

        // Told before, or listed
        shown = []
        source.requests.tellShown = { _, _ in 0 }
        await source.watchShownAddress("address") { received.append($0) }
        XCTAssertEqual(received, [500, 500, 500])
    }
}
