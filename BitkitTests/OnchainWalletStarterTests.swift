@testable import Bitkit
import BitkitCore
import XCTest

@MainActor
final class OnchainWalletStarterTests: XCTestCase {
    private let clock = StarterClock()
    private lazy var wallet = FakeStarterWallet(clock: clock)
    private let gate = StarterGate()

    private func makeStarter(isStarted: Bool = true) -> OnchainWalletStarter {
        let clock = clock, gate = gate
        let starter = OnchainWalletStarter(wallet: wallet, environment: OnchainWalletStarterEnvironment(
            allowsWork: { gate.allowsWork },
            addressTypes: { gate.addressTypes },
            reconcileAccounts: { try gate.reconcileAccounts() },
            now: { clock.now },
            sleep: { try await clock.sleep($0) }
        ))
        if isStarted {
            starter.start()
        }
        return starter
    }

    /// In front, with a wallet that is open and synced.
    private func startedStarter() async -> OnchainWalletStarter {
        let starter = makeStarter()
        starter.setInFront(true)
        await starter.ensureOpen()
        await clock.settle()
        return starter
    }

    // MARK: - Before the start

    /// The screens call some of these on a tap. The app does not use this wallet yet.
    func testBeforeTheStartNoCallReachesTheWallet() async {
        let starter = makeStarter(isStarted: false)
        starter.setOnline(false)
        starter.setOnline(true)
        starter.setInFront(true)
        let isOpen = await starter.ensureOpen()
        XCTAssertFalse(isOpen)
        await starter.retry()
        await starter.refresh()
        await starter.sync()
        starter.requestSync()
        starter.somebodyWaits()
        starter.accountAdded()
        await starter.afterNodeStarted()
        await starter.afterBackupRestored()
        await starter.reconcileWithSettings()
        starter.releaseScan(starter.holdScan(.receive))
        starter.releaseScan(starter.holdScan(.cancel))
        let watch = Task { await starter.watchAddress("address") { _ in XCTFail("A balance was asked for") } }
        await clock.advance(600)
        watch.cancel()
        starter.reset()
        starter.setInFront(false)
        starter.setInFront(true)
        await clock.advance(600)
        XCTAssertEqual(wallet.calls, [])
        XCTAssertEqual(starter.readiness, OnchainReadiness())

        starter.start()
        await starter.ensureOpen()
        XCTAssertTrue(starter.readiness.isOpen)
    }

    // MARK: - The look for paid addresses

    func testTheLookForPaidAddressesComesAfterTheSyncAndHoldsUpNoOther() async {
        let hold = Hold()
        wallet.onPaidLook = { await hold.wait() }
        let starter = await startedStarter()
        XCTAssertEqual(wallet.callsBeforePaidLooks.count, 1)
        XCTAssertEqual(wallet.callsBeforePaidLooks.first?.suffix(2), ["sync", "ahead"])
        XCTAssertTrue(starter.readiness.syncedOnce)
        XCTAssertNotNil(starter.readiness.lastSyncAt)

        wallet.onPaidLook = nil
        await clock.advance(10)
        XCTAssertEqual(wallet.calls.filter { $0 == "sync" }.count, 2)
        hold.release()
        await clock.settle()
    }

    func testAFailedSyncLooksForNoPaidAddress() async {
        wallet.syncError = OnchainWalletNotOpen()
        _ = await startedStarter()
        XCTAssertEqual(wallet.callsBeforePaidLooks.count, 0)
    }

    // MARK: - Open

    func testTheWalletOpensWhileOffline() async {
        let starter = makeStarter()
        starter.setOnline(false)
        starter.setInFront(true)
        let isOpen = await starter.ensureOpen()
        XCTAssertTrue(isOpen)
        XCTAssertTrue(starter.readiness.isOpen)
    }

    func testOnlyAClosedWalletIsOpenedForAFollowUp() async {
        let starter = makeStarter()
        await starter.openIfClosed()
        XCTAssertTrue(starter.readiness.isOpen)
        let calls = wallet.calls
        await starter.openIfClosed()
        XCTAssertEqual(wallet.calls, calls)
    }

    /// The rest of an open applies accounts and reservations, which may wait for the follow-up that asks here.
    func testAFollowUpDoesNotWaitForTheRestOfAnOpenThatRuns() async {
        let hold = Hold()
        wallet.typesHold = hold
        let starter = makeStarter()
        let open = Task { await starter.ensureOpen() }
        await hold.waitUntilReached()
        var isDone = false
        let followUp = Task {
            await starter.openIfClosed()
            isDone = true
        }
        await clock.settle()
        XCTAssertTrue(isDone)
        hold.release()
        await followUp.value
        let isOpen = await open.value
        XCTAssertTrue(isOpen)
        XCTAssertEqual(wallet.count("open"), 1)
    }

    func testAnOpenThatRunsIsJoinedAndAnOpenWalletIsNotOpenedAgain() async {
        let hold = Hold()
        wallet.openHold = hold
        let starter = makeStarter()
        let first = Task { await starter.ensureOpen() }
        await hold.waitUntilReached()
        let second = Task { await starter.ensureOpen() }
        await clock.settle()
        hold.release()
        let results = await [first.value, second.value]
        XCTAssertEqual(results, [true, true])
        XCTAssertEqual(wallet.count("open"), 1)
        let third = await starter.ensureOpen()
        XCTAssertTrue(third)
        XCTAssertEqual(wallet.count("open"), 1)
    }

    func testTheHandlersAreSetBeforeTheFirstOpen() async {
        _ = await startedStarter()
        XCTAssertEqual(Array(wallet.calls.prefix(3)), ["effects", "handler", "open"])
    }

    func testAnOpenWalletThatTheServiceClosedIsOpenedAgain() async {
        let starter = await startedStarter()
        wallet.openWalletIndex = nil
        let isOpen = await starter.ensureOpen()
        XCTAssertTrue(isOpen)
        XCTAssertEqual(wallet.count("open"), 2)
    }

    func testAFailedOpenIsTriedAgainAfterLongerAndLongerWaits() async {
        wallet.openErrors = Array(repeating: OnchainWalletError.Persistence(reason: "disk full"), count: 8)
        let starter = makeStarter()
        let isOpen = await starter.ensureOpen()
        XCTAssertFalse(isOpen)
        XCTAssertEqual(starter.readiness.state, .unavailable(.storage))
        for (index, delay) in [1.0, 2, 4, 8, 16, 30, 30].enumerated() {
            await clock.advance(delay - 0.5)
            XCTAssertEqual(wallet.count("open"), index + 1, "before \(delay)")
            await clock.advance(0.5)
            XCTAssertEqual(wallet.count("open"), index + 2, "after \(delay)")
        }
        await clock.advance(30)
        XCTAssertEqual(starter.readiness.state, .ready)
        XCTAssertEqual(wallet.count("open"), 9)
    }

    func testTheFrontAndTheNetworkTryAFailedOpenAtOnce() async {
        wallet.openErrors = Array(repeating: OnchainWalletOpenError.storeInUse, count: 2)
        let starter = makeStarter()
        await starter.ensureOpen()
        XCTAssertEqual(starter.readiness.state, .unavailable(.other))
        starter.setInFront(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("open"), 2)
        starter.setOnline(false)
        starter.setOnline(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("open"), 3)
        XCTAssertEqual(starter.readiness.state, .ready)
    }

    func testAnOpenThatAnotherTryDoesNotChangeIsNotRepeated() async {
        for (error, reason) in [
            (OnchainWalletOpenError.appUpdateRequired(storeVersion: 9), OnchainReadiness.Unavailable.updateRequired),
            (.mnemonicNotFound, .other),
        ] {
            let before = wallet.count("open")
            wallet.openErrors = [error]
            let starter = makeStarter()
            await starter.ensureOpen()
            XCTAssertEqual(starter.readiness.state, .unavailable(reason))
            starter.setInFront(true)
            await clock.advance(600)
            XCTAssertEqual(wallet.count("open"), before + 1)
            XCTAssertFalse(starter.readiness.isSyncing)
        }
    }

    func testAStoreOfAnotherSeedIsMovedAsideOnce() async {
        wallet.openErrors = [OnchainWalletOpenError.storeOfAnotherWallet]
        let starter = makeStarter()
        var isOpen = await starter.ensureOpen()
        XCTAssertTrue(isOpen)
        XCTAssertEqual(wallet.count("aside"), 1)

        // An open that succeeded gives the next one its try back
        wallet.openWalletIndex = nil
        wallet.openErrors = [OnchainWalletOpenError.storeOfAnotherWallet, OnchainWalletOpenError.storeOfAnotherWallet]
        isOpen = await starter.ensureOpen()
        XCTAssertFalse(isOpen)
        XCTAssertEqual(wallet.count("aside"), 2)
        XCTAssertEqual(starter.readiness.state, .unavailable(.otherWallet))
        wallet.openErrors = [OnchainWalletOpenError.storeOfAnotherWallet]
        await starter.ensureOpen()
        XCTAssertEqual(wallet.count("aside"), 2)
    }

    func testAWipeThatBeginsWhileAStoreIsMovedAsideGetsNoNewStore() async {
        wallet.openErrors = [OnchainWalletOpenError.storeOfAnotherWallet]
        wallet.onAside = { [gate] in gate.allowsWork = false }
        let starter = makeStarter()
        let isOpen = await starter.ensureOpen()
        XCTAssertFalse(isOpen)
        await clock.advance(120)
        XCTAssertEqual(wallet.calls.filter { ["open", "aside"].contains($0) }, ["open", "aside"])
        XCTAssertEqual(starter.readiness.state, .catchingUp)
    }

    func testWhatIsOwedAndTheNetworkAreInTheReadiness() async {
        let starter = makeStarter()
        XCTAssertFalse(starter.readiness.isOpen)
        starter.setInFront(true)
        starter.setOnline(false)
        XCTAssertTrue(starter.readiness.isOffline)
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        await starter.ensureOpen()
        await clock.settle()
        XCTAssertTrue(starter.readiness.isOpen)
        XCTAssertTrue(starter.readiness.isOffline, "an open keeps it")
        wallet.raise()
        await starter.sync()
        XCTAssertTrue(starter.readiness.syncOwed)
        wallet.syncError = nil
        starter.setOnline(true)
        await clock.settle()
        XCTAssertFalse(starter.readiness.isOffline)
        XCTAssertFalse(starter.readiness.syncOwed)
    }

    func testARestoreThatHasNotFinishedIsNoFailure() async {
        wallet.openErrors = [OnchainWalletOpenError.restorePending]
        let starter = makeStarter()
        await starter.ensureOpen()
        XCTAssertEqual(starter.readiness.state, .opening)
        await clock.advance(1)
        XCTAssertEqual(starter.readiness.state, .ready)
    }

    func testAnOpenThatTakesLongerThanAMomentReadsAsCatchingUp() async {
        let hold = Hold()
        wallet.openHold = hold
        let starter = makeStarter()
        XCTAssertEqual(starter.readiness.state, .opening)
        let open = Task { await starter.ensureOpen() }
        await hold.waitUntilReached()
        await clock.advance(4)
        XCTAssertEqual(starter.readiness.state, .opening)
        await clock.advance(2)
        XCTAssertEqual(starter.readiness.state, .catchingUp)

        wallet.openHold = nil
        wallet.openErrors = [OnchainWalletOpenError.restorePending]
        hold.release()
        _ = await open.value
        XCTAssertEqual(starter.readiness.state, .catchingUp, "it does not go back to saying nothing")
        await clock.advance(2)
        XCTAssertEqual(starter.readiness.state, .ready)
        starter.reset()
        XCTAssertEqual(starter.readiness.state, .opening, "the next wallet has its own moment")
    }

    func testAnOpenWalletThatCannotBeLookedAtReadsAsCatchingUp() async {
        wallet.hasFacts = false
        let starter = makeStarter()
        await starter.ensureOpen()
        XCTAssertEqual(starter.readiness.state, .opening)
        await clock.advance(6)
        XCTAssertEqual(starter.readiness.state, .catchingUp)
        XCTAssertFalse(starter.readiness.isHistoryComplete)
    }

    func testAWalletThatWasReadyAndClosedDoesNotStaySilentEither() async {
        let starter = await startedStarter()
        wallet.syncError = OnchainWalletNotOpen()
        await starter.sync()
        XCTAssertEqual(starter.readiness.state, .opening)
        await clock.advance(6)
        XCTAssertEqual(starter.readiness.state, .catchingUp)

        wallet.syncError = nil
        await starter.ensureOpen()
        XCTAssertEqual(starter.readiness.state, .ready)
        wallet.openWalletIndex = nil
        wallet.hasFacts = false
        await starter.ensureOpen()
        XCTAssertEqual(starter.readiness.state, .opening)
        await clock.advance(6)
        XCTAssertEqual(starter.readiness.state, .catchingUp)
    }

    func testNothingStartsWhileAWipeIsAskedFor() async {
        let starter = await startedStarter()
        let calls = wallet.calls
        gate.allowsWork = false
        let isOpen = await starter.ensureOpen()
        XCTAssertFalse(isOpen)
        starter.requestSync()
        await clock.advance(60)
        XCTAssertEqual(wallet.calls, calls)
    }

    func testAResetForgetsTheWalletAndItsRetry() async {
        wallet.openErrors = [OnchainWalletOpenError.storeInUse]
        let starter = makeStarter()
        await starter.ensureOpen()
        starter.reset()
        await clock.advance(600)
        XCTAssertEqual(wallet.count("open"), 1)
        XCTAssertEqual(starter.readiness, OnchainReadiness())
    }

    // MARK: - Settings

    func testWhatTheSettingsNameIsAddedAndNothingIsRemoved() async {
        wallet.types = [.nativeSegwit, .legacy]
        gate.addressTypes = (.taproot, [.taproot, .nestedSegwit])
        _ = await startedStarter()
        XCTAssertEqual(wallet.types, [.taproot, .nativeSegwit, .legacy, .nestedSegwit])
    }

    func testTheWatchOnlyAccountsAreLoadedAfterEachOpenAndAMergedBackup() async {
        gate.reconcileError = OnchainWalletError.AccountXpubMismatch
        let starter = await startedStarter()
        XCTAssertEqual(gate.reconciles, 1)
        XCTAssertTrue(starter.readiness.isOpen, "an account that does not load keeps nothing else out")
        XCTAssertEqual(wallet.count("sync"), 1)
        await starter.afterBackupRestored()
        XCTAssertEqual(gate.reconciles, 2)
        starter.reset()
        await starter.ensureOpen()
        XCTAssertEqual(gate.reconciles, 3)
    }

    func testAWatchOnlyAccountThatDidNotLoadIsLoadedWithTheNextSync() async {
        let starter = makeStarter()
        gate.reconcileError = OnchainWalletError.Persistence(reason: "")
        gate.onReconciled = { [wallet] in
            wallet.current = .starter(scanOwed: true)
            starter.accountAdded()
        }
        var ended = 0
        starter.onSyncEnded = { ended += 1 }
        starter.setInFront(true)
        await starter.ensureOpen()
        await clock.settle()
        XCTAssertEqual(gate.reconciles, 2, "after the open and with the first sync")
        XCTAssertEqual(wallet.count("sync"), 1)
        XCTAssertEqual(wallet.count("scan"), 0)

        gate.reconcileError = nil
        ended = 0
        await clock.advance(30)
        XCTAssertEqual(gate.reconciles, 3)
        XCTAssertEqual(wallet.count("scan"), 1, "the scan finds what the account was paid")
        XCTAssertGreaterThan(ended, 0, "and the balance is read again")

        await clock.advance(120)
        XCTAssertEqual(gate.reconciles, 3, "nothing failed since")
    }

    func testAnAccountOfAnotherSeedIsNotTriedWithTheSyncs() async {
        gate.reconcileError = OnchainWalletError.AccountXpubMismatch
        _ = await startedStarter()
        await clock.advance(120)
        XCTAssertGreaterThan(wallet.count("sync"), 2)
        XCTAssertEqual(gate.reconciles, 1)
    }

    // MARK: - Stop

    func testTheRecoveryScreenClosesTheWalletAndNothingOpensItAgain() async {
        let starter = await startedStarter()
        await starter.stop()
        XCTAssertEqual(wallet.count("stop"), 1)
        XCTAssertEqual(starter.readiness, OnchainReadiness())
        let calls = wallet.calls
        await starter.retry()
        starter.setOnline(false)
        starter.setOnline(true)
        starter.setInFront(false)
        starter.setInFront(true)
        await starter.afterNodeStarted()
        await clock.advance(600)
        XCTAssertEqual(wallet.calls, calls)

        starter.start()
        await starter.ensureOpen()
        XCTAssertTrue(starter.readiness.isOpen)
    }

    func testAStopDuringAnOpenClosesWhatTheOpenBrings() async {
        let hold = Hold()
        wallet.openHold = hold
        let starter = makeStarter()
        let open = Task { await starter.ensureOpen() }
        await hold.waitUntilReached()
        await starter.stop()
        hold.release()
        let isOpen = await open.value
        XCTAssertFalse(isOpen)
        XCTAssertEqual(wallet.calls.last, "stop")
        XCTAssertNil(wallet.openWalletIndex)
        XCTAssertEqual(starter.readiness, OnchainReadiness())
    }

    func testAnOpenGivenUpByAResetTellsNothing() async {
        for fails in [false, true] {
            let hold = Hold()
            wallet = FakeStarterWallet(clock: clock)
            wallet.openHold = hold
            wallet.openErrors = fails ? [OnchainWalletOpenError.storeInUse] : []
            let starter = makeStarter()
            let open = Task { await starter.ensureOpen() }
            await hold.waitUntilReached()
            starter.reset()
            hold.release()
            let isOpen = await open.value
            XCTAssertFalse(isOpen)
            await clock.advance(600)
            XCTAssertEqual(starter.readiness, OnchainReadiness())
            XCTAssertEqual(wallet.count("open"), 1, "a retry of the open that was given up")
            XCTAssertEqual(wallet.count("sync"), 0)
            wallet.openHold = nil
            await starter.ensureOpen()
            XCTAssertTrue(starter.readiness.isOpen)
        }
    }

    func testAMergedBackupAppliesTheReservationsAndSyncsOnceForThem() async {
        let starter = await startedStarter()
        let syncs = wallet.count("sync")
        await starter.afterBackupRestored()
        await clock.settle()
        XCTAssertEqual(wallet.count("reservations"), 1)
        XCTAssertEqual(wallet.count("sync"), syncs, "nothing rose")

        wallet.onApplyReservations = { [wallet] in wallet.raise() }
        await starter.afterBackupRestored()
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), syncs + 1)
        XCTAssertFalse(wallet.current.syncOwed)
    }

    // MARK: - Sync

    func testASyncFollowsTenSecondsAfterTheLastOneEndedAndOnlyInFront() async {
        let starter = await startedStarter()
        XCTAssertEqual(wallet.count("sync"), 1)
        await clock.advance(9)
        XCTAssertEqual(wallet.count("sync"), 1)
        await clock.advance(1)
        XCTAssertEqual(wallet.count("sync"), 2)

        let hold = Hold()
        wallet.syncHold = hold
        await clock.advance(10)
        await clock.advance(60)
        XCTAssertEqual(wallet.count("sync"), 3, "one at a time")
        wallet.syncHold = nil
        hold.release()
        await clock.settle()
        await clock.advance(9)
        XCTAssertEqual(wallet.count("sync"), 3)
        await clock.advance(1)
        XCTAssertEqual(wallet.count("sync"), 4)

        starter.setInFront(false)
        await clock.advance(600)
        XCTAssertEqual(wallet.count("sync"), 4)
        starter.setInFront(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 5)

        // Left while a sync runs: its end starts no timer
        let lastHold = Hold()
        wallet.syncHold = lastHold
        await clock.advance(10)
        XCTAssertEqual(wallet.count("sync"), 6)
        starter.setInFront(false)
        wallet.syncHold = nil
        lastHold.release()
        await clock.settle()
        await clock.advance(600)
        XCTAssertEqual(wallet.count("sync"), 6)
    }

    func testTheTimerSkipsWhileOfflineAndTheNetworkSyncsAtOnce() async {
        let starter = await startedStarter()
        starter.setOnline(false)
        await clock.advance(120)
        XCTAssertEqual(wallet.count("sync"), 1)
        starter.setOnline(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 2)
        await clock.advance(10)
        XCTAssertEqual(wallet.count("sync"), 3)
    }

    func testAFailedSyncIsShownAndDoesNotSpin() async {
        let starter = await startedStarter()
        let last = starter.readiness.lastSyncAt
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        starter.requestSync(afterChange: true)
        starter.requestSync(afterChange: true)
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 2)
        XCTAssertTrue(starter.readiness.lastSyncFailed)
        XCTAssertEqual(starter.readiness.lastSyncAt, last)
        XCTAssertEqual(starter.readiness.state, .ready)
        wallet.syncError = nil
        await clock.advance(10)
        XCTAssertFalse(starter.readiness.lastSyncFailed)
        XCTAssertEqual(starter.readiness.lastSyncAt, clock.now)
    }

    func testASyncThatAChangeEndedIsRepeatedAtOnceAndIsNoFailure() async {
        let starter = await startedStarter()
        await clock.advance(3)
        let before = starter.readiness, hold = Hold()
        wallet.supersededSyncs = 1
        wallet.onSuperseded = { [wallet] in wallet.syncHold = hold }
        starter.requestSync()
        await hold.waitUntilReached()
        XCTAssertEqual(wallet.count("sync"), 3)
        XCTAssertEqual(starter.readiness, before, "neither failed nor synced")
        await clock.advance(OnchainWalletStarter.Interval.longSync)
        XCTAssertTrue(starter.isSyncLong, "still one sync for whoever waits")
        wallet.syncHold = nil
        hold.release()
        await clock.settle()
        XCTAssertEqual(starter.readiness.lastSyncAt, clock.now)
        XCTAssertFalse(starter.readiness.lastSyncFailed)
        XCTAssertEqual(wallet.count("sync"), 3)
    }

    func testASecondSyncInARowThatAChangeEndedWaitsForTheTimer() async {
        let starter = await startedStarter()
        let before = starter.readiness
        wallet.supersededSyncs = 2
        starter.requestSync()
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 3)
        XCTAssertEqual(starter.readiness, before, "neither failed nor synced")
        await clock.advance(10)
        XCTAssertEqual(wallet.count("sync"), 4)
        XCTAssertEqual(starter.readiness.lastSyncAt, clock.now)
    }

    func testAWalletThatCannotCatchUpSaysSoAndGoesOnByItself() async {
        wallet.current = .starter(syncedOnce: false, completeOnce: false)
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        let starter = await startedStarter()
        let failed = t("wallet__onchain_abandon_sync")
        XCTAssertEqual(starter.readiness.state, .catchingUp)
        XCTAssertEqual(starter.readiness.shownRefusal, failed)
        await clock.advance(10)
        XCTAssertEqual(starter.readiness.shownRefusal, failed, "no other text while the next try runs into the same")

        starter.setOnline(false)
        XCTAssertEqual(starter.readiness.shownRefusal, failed)

        // The network returns, and the sync takes a while
        let hold = Hold()
        wallet.syncHold = hold
        wallet.syncError = nil
        starter.setOnline(true)
        await hold.waitUntilReached()
        XCTAssertEqual(starter.readiness.shownRefusal, OnchainReadiness.catchingUpText)
        wallet.syncHold = nil
        hold.release()
        await clock.settle()
        XCTAssertEqual(starter.readiness.state, .ready)
        XCTAssertNil(starter.readiness.shownRefusal)
    }

    func testAServerThatReturnsEndsTheFailureWithTheNextSync() async {
        wallet.current = .starter(syncedOnce: false, completeOnce: false)
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        let starter = await startedStarter()
        XCTAssertTrue(starter.readiness.hasFailedToCatchUp)
        wallet.syncError = nil
        await clock.advance(10)
        XCTAssertEqual(starter.readiness.state, .ready)
        XCTAssertNil(starter.readiness.shownRefusal)
    }

    func testAChangeDuringASyncThatFailsWaitsForTheTimer() async {
        let starter = await startedStarter()
        let hold = Hold()
        wallet.syncHold = hold
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        starter.requestSync()
        await hold.waitUntilReached()
        starter.requestSync(afterChange: true)
        wallet.syncHold = nil
        hold.release()
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 2)
        await clock.advance(10)
        XCTAssertEqual(wallet.count("sync"), 3)
    }

    func testASyncThatFindsAScanRunningIsNoFailure() async {
        let starter = await startedStarter()
        wallet.syncError = OnchainScanRunning()
        await starter.sync()
        XCTAssertFalse(starter.readiness.lastSyncFailed)
    }

    func testRaisesDuringASyncGiveOneMoreAndNoneWhenThatSyncPaidForThem() async {
        let starter = await startedStarter()
        let hold = Hold()
        wallet.syncHold = hold
        let sync = Task { await starter.sync() }
        await hold.waitUntilReached()
        // The first of them is not paid by the sync that runs
        wallet.syncPays = false
        for _ in 0 ..< 10 {
            wallet.raise()
        }
        await clock.settle()
        wallet.syncHold = nil
        wallet.onSyncEnd = { [wallet] in wallet.syncPays = true }
        hold.release()
        await sync.value
        XCTAssertEqual(wallet.count("sync"), 3)

        let second = Hold()
        wallet.syncHold = second
        let last = Task { await starter.sync() }
        await second.waitUntilReached()
        wallet.raise()
        await clock.settle()
        wallet.syncHold = nil
        second.release()
        await last.value
        XCTAssertEqual(wallet.count("sync"), 4)
    }

    func testARaiseSyncsAtOnceInFrontAndAtTheNextFrontOtherwise() async {
        let starter = await startedStarter()
        wallet.raise()
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 2)
        starter.setInFront(false)
        wallet.raise()
        await clock.advance(60)
        XCTAssertEqual(wallet.count("sync"), 2)
        starter.setInFront(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 3)
    }

    /// The receive screen: an address was refused for want of a sync, while the readiness owed nothing.
    func testARaiseWhileReadyIsPublishedAndBringsTheAddressAfterTheSync() async {
        let starter = await startedStarter()
        XCTAssertFalse(starter.readiness.syncOwed)
        let hold = Hold()
        wallet.syncHold = hold
        wallet.raise()
        await hold.waitUntilReached()
        let waiting = starter.readiness
        XCTAssertTrue(waiting.syncOwed)
        XCTAssertNil(waiting.sendRefusal, "an owed sync holds no send back")
        wallet.syncHold = nil
        hold.release()
        await clock.settle()
        XCTAssertFalse(starter.readiness.syncOwed)
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: waiting, to: starter.readiness))
    }

    func testTheWatchOnlyAccountsAreRevealedFurtherAfterASyncThatSucceeded() async {
        let starter = await startedStarter()
        XCTAssertEqual(wallet.count("ahead"), 1)
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        await starter.sync()
        XCTAssertEqual(wallet.count("ahead"), 1)
    }

    func testTheStartOfTheNodeReadsItsIndexesAgainAndSyncs() async {
        let starter = await startedStarter()
        await starter.afterNodeStarted()
        await clock.settle()
        XCTAssertEqual(wallet.calls.suffix(3), ["reread", "sync", "ahead"])
        XCTAssertEqual(wallet.count("sync"), 2)
    }

    func testPullToRefreshWaitsForASyncAndNeverForAScan() async {
        let starter = await startedStarter()
        await starter.refresh()
        XCTAssertEqual(wallet.count("sync"), 2)

        wallet.current = .starter(scanOwed: true)
        let hold = Hold()
        wallet.scanHold = hold
        await starter.sync()
        await hold.waitUntilReached()
        XCTAssertTrue(starter.readiness.scanRunning)
        await starter.refresh()
        XCTAssertEqual(wallet.count("sync"), 3)
        hold.release()
        await clock.settle()
    }

    // MARK: - The owed scan

    func testAnOwedScanRunsAfterASyncAndIsFollowedByOne() async {
        wallet.current = .starter(syncedOnce: false, completeOnce: false, scanOwed: true)
        let starter = await startedStarter()
        XCTAssertEqual(wallet.calls.filter { ["sync", "scan"].contains($0) }, ["sync", "scan", "sync"])
        XCTAssertEqual(starter.readiness.state, .ready)
        XCTAssertFalse(starter.readiness.scanRunning)
        XCTAssertFalse(starter.readiness.isSyncing)
    }

    func testTheEndOfEachSyncAndScanThatSucceededIsTold() async {
        wallet.current = .starter(scanOwed: true)
        let starter = makeStarter()
        var ends = 0
        starter.onSyncEnded = { ends += 1 }
        starter.setInFront(true)
        await starter.ensureOpen()
        await clock.settle()
        XCTAssertEqual(wallet.calls.filter { ["sync", "scan"].contains($0) }, ["sync", "scan", "sync"])
        XCTAssertEqual(ends, 3)
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        await starter.sync()
        XCTAssertEqual(ends, 3)
    }

    func testNoScanStartsWithoutASyncThatSucceededOrOutOfFront() async {
        wallet.current = .starter(scanOwed: true)
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        let starter = await startedStarter()
        await clock.advance(60)
        XCTAssertEqual(wallet.count("scan"), 0)
        // Nor when a screen gives it free
        starter.releaseScan(starter.holdScan(.receive))
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 0)

        starter.setInFront(false)
        wallet.syncError = nil
        await starter.sync()
        await clock.settle()
        starter.releaseScan(starter.holdScan(.receive))
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 0)

        // The return needs a sync of its own
        wallet.syncError = OnchainWalletError.Connection(reason: "")
        starter.setInFront(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 0)
        wallet.syncError = nil
        await clock.advance(10)
        XCTAssertEqual(wallet.count("scan"), 1)
    }

    func testNoSyncRunsBesideAScan() async {
        wallet.current = .starter(scanOwed: true)
        let hold = Hold()
        wallet.scanHold = hold
        let starter = await startedStarter()
        wallet.raise()
        starter.requestSync(afterChange: true)
        await clock.advance(120)
        XCTAssertEqual(wallet.count("sync"), 1)
        hold.release()
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 2)
    }

    func testAnImportThatEndsLateIsSyncedBeforeTheScan() async {
        wallet.current = .starter(scanOwed: true, importOwed: true)
        wallet.runningImports = 1
        wallet.onImportEnd = { [wallet] in wallet.current = .starter(scanOwed: true) }
        _ = await startedStarter()
        XCTAssertEqual(wallet.calls.filter { ["sync", "wait", "scan"].contains($0) }, ["sync", "wait", "sync", "scan", "sync"])
    }

    /// The sync began with the import owed, so it does not make the wallet complete. The import raised nothing.
    func testAnImportThatEndsDuringASyncIsSyncedOnceMoreBeforeTheScan() async {
        wallet.current = .starter(completeOnce: false, scanOwed: true, importOwed: true)
        let hold = Hold()
        wallet.syncHold = hold
        let starter = makeStarter()
        starter.setInFront(true)
        let open = Task { await starter.ensureOpen() }
        await hold.waitUntilReached()
        wallet.syncHold = nil
        wallet.current = .starter(completeOnce: false, scanOwed: true)
        var statesAtScan: [OnchainReadiness.State] = []
        // The next one counts
        wallet.onSyncEnd = { [wallet] in
            guard wallet.count("sync") == 2 else { return }
            wallet.current = .starter(scanOwed: true)
        }
        wallet.onScanEnd = { statesAtScan.append(starter.readiness.state) }
        hold.release()
        _ = await open.value
        await clock.settle()
        XCTAssertEqual(wallet.calls.filter { ["sync", "scan"].contains($0) }, ["sync", "sync", "scan", "sync"])
        XCTAssertEqual(statesAtScan, [.ready])
    }

    /// The settings add an address type while the wallet opens, which asks for the first sync at once.
    func testTheFirstSyncKnowsThatTheImportIsOwed() async {
        gate.addressTypes = (.nativeSegwit, [.nativeSegwit, .taproot])
        // The sync for the new type begins while the open still reads what is owed
        wallet.factsYields = 5
        wallet.current = .starter(completeOnce: false, scanOwed: true, importOwed: true)
        wallet.onSyncEnd = { [wallet] in
            // The first one began with the import owed, the second one counts
            guard wallet.count("sync") <= 2 else { return }
            wallet.current = .starter(completeOnce: wallet.count("sync") == 2, scanOwed: true)
        }
        let starter = makeStarter()
        starter.setInFront(true)
        await starter.ensureOpen()
        await clock.settle()
        XCTAssertEqual(wallet.calls.filter { ["sync", "scan"].contains($0) }, ["sync", "sync", "scan", "sync"])
        XCTAssertEqual(starter.readiness.state, .ready)
    }

    func testTheSyncAfterAnImportIsNotRepeatedWhenItDoesNotHelp() async {
        wallet.current = .starter(completeOnce: false, scanOwed: true, importOwed: true)
        wallet.scanRuns = false
        wallet.onSyncEnd = { [wallet] in wallet.current = .starter(completeOnce: false, scanOwed: true) }
        _ = await startedStarter()
        XCTAssertEqual(wallet.count("sync"), 2)
    }

    func testInTheBackgroundNoSyncBeginsAndTheReturnToTheFrontAsksForOne() async {
        let starter = makeStarter()
        await starter.ensureOpen()
        await clock.settle()
        XCTAssertEqual(starter.readiness.state, .ready, "the open itself needs no sync")
        await starter.afterNodeStarted()
        wallet.onApplyReservations = { [wallet] in wallet.raise() }
        await starter.afterBackupRestored()
        starter.somebodyWaits()
        await starter.sync()
        await clock.advance(600)
        XCTAssertEqual(wallet.count("sync"), 0)

        starter.setInFront(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), 1)
    }

    func testASyncThatIsUnderWayIsNotFollowedByAnotherInTheBackground() async {
        let starter = await startedStarter()
        let syncs = wallet.count("sync")
        let hold = Hold()
        wallet.syncHold = hold
        starter.requestSync()
        await hold.waitUntilReached()
        starter.somebodyWaits()
        starter.setInFront(false)
        wallet.syncHold = nil
        hold.release()
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), syncs + 1)
        starter.setInFront(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("sync"), syncs + 2)
    }

    func testAnImportThatFailedDoesNotHoldTheScan() async {
        wallet.current = .starter(scanOwed: true, importOwed: true)
        wallet.runningImports = 1
        _ = await startedStarter()
        XCTAssertEqual(wallet.calls.filter { ["sync", "wait", "scan"].contains($0) }, ["sync", "wait", "scan", "sync"])
    }

    func testAFailedScanWaitsLongerEachTime() async {
        wallet.current = .starter(scanOwed: true)
        wallet.scanError = OnchainWalletError.Connection(reason: "")
        let starter = await startedStarter()
        XCTAssertEqual(wallet.count("scan"), 1)
        XCTAssertTrue(starter.readiness.lastScanFailed)
        await clock.advance(2200)
        let times = wallet.scanTimes
        XCTAssertEqual(zip(times, times.dropFirst()).map { $1.timeIntervalSince($0) }, [60, 120, 240, 480, 600, 600])
    }

    func testTheFrontTheNetworkAndSomebodyWhoWaitsEndTheDelayOfTheScan() async {
        wallet.current = .starter(scanOwed: true)
        wallet.scanError = OnchainWalletError.Connection(reason: "")
        let starter = await startedStarter()
        starter.setInFront(false)
        starter.setInFront(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 2)
        starter.setOnline(false)
        starter.setOnline(true)
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 3)
        starter.somebodyWaits()
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 4)
        await starter.retry()
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 5)
        await clock.advance(50)
        XCTAssertEqual(wallet.count("scan"), 5)
    }

    func testAScanEndedByAServerChangeIsNoFailure() async {
        wallet.current = .starter(scanOwed: true)
        wallet.scanError = OnchainWalletError.SyncSuperseded
        wallet.onScanEnd = { [wallet] in wallet.scanError = nil }
        let starter = await startedStarter()
        XCTAssertFalse(starter.readiness.lastScanFailed)
        XCTAssertEqual(wallet.count("scan"), 2)
    }

    func testAScanThatDoesNotCountIsDelayedUnlessAnAccountWasAdded() async {
        wallet.current = .starter(scanOwed: true)
        wallet.scanPays = false
        let starter = await startedStarter()
        await clock.advance(50)
        XCTAssertEqual(wallet.count("scan"), 1)
        XCTAssertFalse(starter.readiness.lastScanFailed)
        await clock.advance(10)
        XCTAssertEqual(wallet.count("scan"), 2)

        let hold = Hold()
        wallet.scanHold = hold
        starter.somebodyWaits()
        await hold.waitUntilReached()
        starter.accountAdded()
        wallet.scanHold = nil
        wallet.onScanEnd = { [wallet] in wallet.scanPays = true }
        hold.release()
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 4)
    }

    func testAScanThatCouldNotStartIsTriedAfterTheNextSync() async {
        wallet.current = .starter(scanOwed: true)
        wallet.scanRuns = false
        _ = await startedStarter()
        XCTAssertEqual(wallet.count("scan"), 1)
        XCTAssertEqual(wallet.count("sync"), 1, "it must not spin")
        wallet.scanRuns = true
        await clock.advance(10)
        XCTAssertEqual(wallet.count("scan"), 2)
    }

    /// An address type that is off is loaded for its look again, and had its scan before the app ended.
    func testATypeThatWasLoadedInPlaceOfAScanIsSyncedAtOnce() async {
        wallet.current = .starter(scanOwed: true)
        wallet.scanRuns = false
        wallet.onScanEnd = { [weak self] in self?.wallet.current = .starter(syncOwed: true) }
        let starter = await startedStarter()
        XCTAssertEqual(wallet.calls.filter { ["sync", "scan"].contains($0) }, ["sync", "scan", "sync"])
        XCTAssertFalse(starter.readiness.syncOwed)
    }

    // MARK: - Holds

    /// It shows an address before its scan, and money can be missing until the scan ended. A cancel holds it back still.
    func testTheReceiveScreenOfARestoredWalletHoldsNoScanBack() async {
        wallet.current = .starter(scanOwed: true, isRestored: true)
        let starter = makeStarter()
        _ = starter.holdScan(.receive)
        starter.setInFront(true)
        await starter.ensureOpen()
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 1)

        wallet.current = .starter(scanOwed: true, isRestored: true)
        let cancel = starter.holdScan(.cancel)
        await clock.advance(30)
        XCTAssertEqual(wallet.count("scan"), 1)
        starter.releaseScan(cancel)
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 2)
    }

    /// Its address comes with the first whole sync, while the scan is still owed and the screen holds it back.
    func testTheReceiveScreenOfAWalletUpdatedInPlaceAsksAgainWhenTheWalletIsReady() async {
        wallet.current = .starter(syncedOnce: false, completeOnce: false, scanOwed: true)
        let hold = Hold()
        wallet.syncHold = hold
        let starter = makeStarter()
        _ = starter.holdScan(.receive)
        starter.setInFront(true)
        await starter.ensureOpen()
        await hold.waitUntilReached()
        let waiting = starter.readiness
        XCTAssertNotEqual(waiting.state, .ready)
        wallet.current = .starter(scanOwed: true)
        wallet.syncHold = nil
        hold.release()
        await clock.settle()
        XCTAssertTrue(starter.readiness.scanOwed)
        XCTAssertTrue(ReceiveQr.mayBringAddress(from: waiting, to: starter.readiness))
        XCTAssertEqual(wallet.count("scan"), 0)
    }

    func testAScreenHoldsTheScanBackForTenMinutesPerStartOfTheApp() async {
        wallet.current = .starter(scanOwed: true)
        let starter = makeStarter()
        let hold = starter.holdScan(.receive)
        starter.setInFront(true)
        await starter.ensureOpen()
        await clock.advance(300)
        XCTAssertEqual(wallet.count("scan"), 0)
        XCTAssertGreaterThan(wallet.count("sync"), 25, "the screen gets its syncs")
        starter.releaseScan(hold)
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 1, "it starts when the screen closes")

        // What was used counts
        wallet.current = .starter(scanOwed: true)
        _ = starter.holdScan(.receive)
        await clock.advance(290)
        XCTAssertEqual(wallet.count("scan"), 1)
        await clock.advance(20)
        XCTAssertEqual(wallet.count("scan"), 2)
        wallet.current = .starter(scanOwed: true)
        await clock.advance(10)
        XCTAssertEqual(wallet.count("scan"), 3, "nothing is left")
    }

    func testOnlyTheTimeCountsInWhichAScanCouldStart() async {
        let starter = await startedStarter()
        _ = starter.holdScan(.receive)
        // Nothing is owed
        await clock.advance(1200)
        wallet.current = .starter(scanOwed: true)
        await clock.advance(20)
        XCTAssertEqual(wallet.count("scan"), 0)
        // Out of front nothing can start
        starter.setInFront(false)
        await clock.advance(1200)
        starter.setInFront(true)
        await clock.advance(500)
        XCTAssertEqual(wallet.count("scan"), 0)
        await clock.advance(100)
        XCTAssertEqual(wallet.count("scan"), 1)
    }

    /// The screen's next address can hold before the task of the last one gives back its own.
    func testAHoldGivenBackLeavesTheOneTakenSince() async {
        wallet.current = .starter(scanOwed: true)
        let starter = makeStarter()
        let first = starter.holdScan(.receive)
        let second = starter.holdScan(.receive)
        starter.setInFront(true)
        await starter.ensureOpen()
        starter.releaseScan(first)
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 0)
        starter.releaseScan(second)
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 1)
    }

    func testAnOfferedCancelHoldsTheScanOnlyWhenTheWalletCanSend() async {
        wallet.current = .starter(completeOnce: false, scanOwed: true)
        let starter = makeStarter()
        let hold = starter.holdScan(.cancel)
        starter.setInFront(true)
        await starter.ensureOpen()
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 1)
        XCTAssertEqual(starter.readiness.state, .ready)

        wallet.current = .starter(scanOwed: true)
        await clock.advance(30)
        XCTAssertEqual(wallet.count("scan"), 1)
        starter.releaseScan(hold)
        await clock.settle()
        XCTAssertEqual(wallet.count("scan"), 2)
    }

    // MARK: - The shown address

    func testTheShownAddressIsAskedForEveryFiveSecondsAndAChangeSyncs() async {
        let starter = await startedStarter()
        let seen = SeenBalances()
        let watch = Task { await starter.watchAddress("address") { seen.append($0) } }
        await clock.settle()
        XCTAssertEqual(seen.values, [0])
        XCTAssertEqual(wallet.count("sync"), 1, "an unpaid address needs no sync")
        wallet.addressSats = 700
        await clock.advance(5)
        XCTAssertEqual(seen.values, [0, 700])
        XCTAssertEqual(wallet.count("sync"), 2)
        await clock.advance(5)
        XCTAssertEqual(seen.values, [0, 700, 700], "what it means can have changed")
        XCTAssertEqual(wallet.count("sync"), 2)
        XCTAssertEqual(wallet.count("balance"), 3)
        watch.cancel()
        await watch.value
        await clock.advance(5)
        XCTAssertEqual(wallet.count("balance"), 3)
    }

    /// The receive screen shows "address", and what it tells the user.
    private func watching(
        _ starter: OnchainWalletStarter
    ) throws -> (told: SeenBalances, shown: OnchainShownAddresses, stop: () async -> Void) {
        let suite = "OnchainWalletStarterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let shown = OnchainShownAddresses(defaults: defaults)
        let source = OnchainReadinessSource()
        let wiring = OnchainWalletWiring(
            starter: starter, source: source, defaults: defaults,
            tellShown: { shown.tell(address: $0, sats: $1, listed: []) }
        )
        let told = SeenBalances()
        let watch = Task { await source.watchShownAddress("address") { told.append($0) } }
        return (told, shown, {
            watch.cancel()
            await watch.value
            defaults.removePersistentDomain(forName: suite)
            withExtendedLifetime(wiring) {}
        })
    }

    func testAPaymentToTheShownAddressIsToldWithinOnePollWhileTheScanGoesOn() async throws {
        wallet.current = .starter(scanOwed: true, isRestored: true)
        let scan = Hold()
        wallet.scanHold = scan
        let starter = await startedStarter()
        await scan.waitUntilReached()
        let screen = try watching(starter)
        await clock.settle()
        XCTAssertEqual(screen.told.values, [])

        wallet.addressSats = 6002
        await clock.advance(5)
        XCTAssertEqual(screen.told.values, [6002])
        XCTAssertTrue(starter.readiness.scanRunning, "the scan has not ended")
        await clock.advance(60)
        XCTAssertEqual(screen.told.values, [6002], "told once")

        await screen.stop()
        scan.release()
        await clock.settle()
    }

    /// The sync after the first one of a restored wallet asks for all it revealed, which takes minutes on a slow server.
    func testAPaymentToTheShownAddressIsToldWithinOnePollWhileALongSyncGoesOn() async throws {
        let starter = await startedStarter()
        let sync = Hold()
        wallet.syncHold = sync
        starter.requestSync()
        await sync.waitUntilReached()
        let screen = try watching(starter)
        await clock.advance(20)
        XCTAssertEqual(screen.told.values, [])

        wallet.addressSats = 6003
        await clock.advance(5)
        XCTAssertEqual(screen.told.values, [6003])
        await clock.advance(60)
        XCTAssertEqual(screen.told.values, [6003], "told once")
        // What the sync lists then is told already
        let payment = OnchainPaidActivity(txid: "txid", sats: 6003, isSeen: false)
        XCTAssertEqual(screen.shown.takeTold(["address": payment]), 6003)

        await screen.stop()
        wallet.syncHold = nil
        sync.release()
        await clock.settle()
    }

    func testAShortSyncIsLeftToAnnounceThePayment() async throws {
        let starter = await startedStarter()
        let screen = try watching(starter)
        await clock.settle()
        let sync = Hold()
        wallet.syncHold = sync
        wallet.addressSats = 6003
        await clock.advance(5)
        await sync.waitUntilReached()
        await clock.advance(4)
        wallet.syncHold = nil
        sync.release()
        await clock.advance(60)
        XCTAssertEqual(screen.told.values, [])
        await screen.stop()
    }

    func testAPaymentSeenWhileASyncIsStillShortIsLeftToIt() async throws {
        let starter = await startedStarter()
        let screen = try watching(starter)
        await clock.settle()
        await clock.advance(3)
        let sync = Hold()
        wallet.syncHold = sync
        wallet.addressSats = 6003
        starter.requestSync()
        await sync.waitUntilReached()
        // The screen asks 2 s after the sync began
        await clock.advance(2)
        XCTAssertEqual(wallet.count("balance"), 2)
        XCTAssertEqual(screen.told.values, [])
        await clock.advance(2)
        XCTAssertFalse(starter.isSyncLong)
        await clock.advance(1)
        XCTAssertTrue(starter.isSyncLong)
        wallet.syncHold = nil
        sync.release()
        await clock.advance(60)
        XCTAssertFalse(starter.isSyncLong)
        XCTAssertEqual(screen.told.values, [])
        await screen.stop()
    }

    func testAPaymentSeenJustBeforeTheScanStartsIsToldOnce() async throws {
        wallet.current = .starter(scanOwed: true)
        let scan = Hold()
        wallet.scanHold = scan
        let starter = makeStarter()
        let held = starter.holdScan(.receive)
        starter.setInFront(true)
        await starter.ensureOpen()
        await clock.settle()
        let screen = try watching(starter)
        wallet.addressSats = 6004
        await clock.advance(5)
        XCTAssertEqual(screen.told.values, [], "the sync announces it")
        starter.releaseScan(held)
        await scan.waitUntilReached()
        await clock.advance(5)
        XCTAssertEqual(screen.told.values, [6004])
        await clock.advance(60)
        XCTAssertEqual(screen.told.values, [6004])
        await screen.stop()
        scan.release()
        await clock.settle()
    }

    func testAnAnswerThatNeverComesHoldsUpOnlyItsOwnPoll() async throws {
        wallet.current = .starter(scanOwed: true, isRestored: true)
        let scan = Hold()
        wallet.scanHold = scan
        let starter = await startedStarter()
        await scan.waitUntilReached()
        let stalled = Hold()
        wallet.addressHolds = [stalled]
        let screen = try watching(starter)
        await clock.settle()
        wallet.addressSats = 6005
        await clock.advance(9)
        XCTAssertEqual(wallet.count("balance"), 1)
        await clock.advance(6)
        XCTAssertEqual(wallet.count("balance"), 2)
        XCTAssertEqual(screen.told.values, [6005])

        // The late answer changes nothing
        stalled.release()
        await clock.settle()
        XCTAssertEqual(screen.told.values, [6005])
        await screen.stop()
        scan.release()
        await clock.settle()
    }

    func testNoMoreThanThreeRequestsAreLeftOpenByAllScreensTogether() async {
        let starter = await startedStarter()
        let stalled = (0 ..< 4).map { _ in Hold() }
        wallet.addressHolds = stalled
        for _ in 0 ..< 2 {
            // A screen that closes leaves its request behind
            let watch = Task { await starter.watchAddress("address") { _ in XCTFail("answered") } }
            await clock.settle()
            watch.cancel()
            await watch.value
        }
        XCTAssertEqual(wallet.count("balance"), 2)

        let seen = SeenBalances()
        let watch = Task { await starter.watchAddress("address") { seen.append($0) } }
        await clock.settle()
        XCTAssertEqual(wallet.count("balance"), 3)
        await clock.advance(120)
        XCTAssertEqual(wallet.count("balance"), 3, "three are open")

        wallet.addressHolds = []
        wallet.addressSats = 5
        stalled[1].release()
        await clock.advance(5)
        XCTAssertEqual(wallet.count("balance"), 4)
        XCTAssertEqual(seen.values, [5])
        watch.cancel()
        await watch.value
        stalled[0].release()
        stalled[2].release()
        await clock.settle()
    }

    func testRequestsThatStallAtOneServerDoNotKeepTheNextOneFromBeingAsked() async {
        let starter = await startedStarter()
        let stalled = (0 ..< 3).map { _ in Hold() }
        wallet.addressHolds = stalled
        let seen = SeenBalances()
        let watch = Task { await starter.watchAddress("address") { seen.append($0) } }
        await clock.settle()
        await clock.advance(120)
        XCTAssertEqual(wallet.balanceServers, Array(repeating: "tcp://first:50001", count: 3))

        wallet.server = "tcp://second:50001"
        wallet.addressSats = 5
        await clock.advance(5)
        XCTAssertEqual(wallet.balanceServers.dropFirst(3), ["tcp://second:50001"])
        XCTAssertEqual(seen.values, [5])

        // What the first server still owes counts there
        wallet.server = "tcp://first:50001"
        await clock.advance(20)
        XCTAssertEqual(wallet.balanceServers.count, 4)
        watch.cancel()
        await watch.value
        for hold in stalled {
            hold.release()
        }
        await clock.settle()
    }

    func testTheFixedReadinessOfScreensOwesNothing() {
        XCTAssertEqual(OnchainReadiness.ready.state, .ready)
        XCTAssertTrue(OnchainReadiness.ready.syncedOnce)
        XCTAssertFalse(OnchainReadiness.ready.isSyncing)
        XCTAssertFalse(OnchainReadiness.ready.scanOwed)
    }
}

/// What the starter's environment answers.
private final class StarterGate: @unchecked Sendable {
    var allowsWork = true
    var addressTypes: (selected: Bitkit.AddressType, monitored: [Bitkit.AddressType]) = (.nativeSegwit, [.nativeSegwit])
    var reconcileError: Error?
    var onReconciled: @MainActor () -> Void = {}
    private(set) var reconciles = 0

    @MainActor
    func reconcileAccounts() throws {
        reconciles += 1
        if let reconcileError {
            throw reconcileError
        }
        onReconciled()
    }
}

@MainActor
private final class SeenBalances {
    private(set) var values: [UInt64] = []

    func append(_ sats: UInt64) {
        values.append(sats)
    }
}

private extension OnchainWalletFacts {
    static func starter(
        syncedOnce: Bool = true, completeOnce: Bool = true, scanOwed: Bool = false, importOwed: Bool = false, syncOwed: Bool = false,
        isRestored: Bool = false
    ) -> Self {
        Self(
            syncedOnce: syncedOnce, completeOnce: completeOnce, scanOwed: scanOwed, importOwed: importOwed, syncOwed: syncOwed,
            isRestored: isRestored
        )
    }
}

/// Time that moves only when a test moves it.
@MainActor
private final class StarterClock {
    private(set) nonisolated(unsafe) var now = Date(timeIntervalSince1970: 1_700_000_000)
    private var sleepers: [Int: (deadline: Date, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var nextId = 0
    private var cancelled: Set<Int> = []

    func sleep(_ seconds: TimeInterval) async throws {
        nextId += 1
        let id = nextId
        let deadline = now.addingTimeInterval(seconds)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || cancelled.contains(id) {
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleepers[id] = (deadline, continuation)
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        cancelled.insert(id)
        sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    }

    /// Lets everything run that does not wait for the time.
    func settle() async {
        for _ in 0 ..< 200 {
            await Task.yield()
        }
    }

    func advance(_ seconds: TimeInterval) async {
        let end = now.addingTimeInterval(seconds)
        await settle()
        while let next = sleepers.min(by: { ($0.value.deadline, $0.key) < ($1.value.deadline, $1.key) }), next.value.deadline <= end {
            now = max(now, next.value.deadline)
            sleepers.removeValue(forKey: next.key)
            next.value.continuation.resume()
            await settle()
        }
        now = end
    }
}

@MainActor
private final class FakeStarterWallet: OnchainStarterWallet {
    var calls: [String] = []
    var openWalletIndex: Int?
    var openErrors: [Error] = []
    var openHold: Hold?
    var typesHold: Hold?
    var onAside: (() -> Void)?
    var current = OnchainWalletFacts.starter()
    var hasFacts = true
    var factsYields = 0
    var types: [Bitkit.AddressType] = [.nativeSegwit]

    var syncError: Error?
    /// So many of the next syncs end because an account was unloaded meanwhile.
    var supersededSyncs = 0
    var onSuperseded: () -> Void = {}
    var syncHold: Hold?
    var syncPays = true
    var onSyncEnd: (() -> Void)?
    var scanError: Error?
    var scanHold: Hold?
    var scanPays = true
    var scanRuns = true
    var onScanEnd: (() -> Void)?
    private(set) var scanTimes: [Date] = []
    var runningImports = 0
    var onImportEnd: (() -> Void)?
    var onApplyReservations: (() -> Void)?
    var addressSats: UInt64 = 0
    /// One for each of the next requests.
    var addressHolds: [Hold] = []

    private let clock: StarterClock
    private var onSyncOwed: @Sendable () -> Void = {}

    init(clock: StarterClock) {
        self.clock = clock
    }

    func count(_ call: String) -> Int {
        calls.filter { $0 == call }.count
    }

    func raise() {
        current = .starter(
            syncedOnce: current.syncedOnce, completeOnce: current.completeOnce, scanOwed: current.scanOwed, importOwed: current.importOwed,
            syncOwed: true
        )
        onSyncOwed()
    }

    func setEventEffects(_: OnchainEventEffects) {
        calls.append("effects")
    }

    func setSyncOwedHandler(_ handler: @escaping @Sendable () -> Void) {
        calls.append("handler")
        onSyncOwed = handler
    }

    func open(walletIndex: Int) async throws -> OnchainWalletOpenResult {
        calls.append("open")
        await openHold?.wait()
        if !openErrors.isEmpty {
            throw openErrors.removeFirst()
        }
        openWalletIndex = walletIndex
        return OnchainWalletOpenResult()
    }

    func stop() {
        calls.append("stop")
        openWalletIndex = nil
    }

    var server = "tcp://first:50001"
    private(set) var balanceServers: [String] = []

    func moveStoreAside(walletIndex _: Int) {
        calls.append("aside")
        onAside?()
    }

    func facts() async throws -> OnchainWalletFacts {
        for _ in 0 ..< factsYields {
            await Task.yield()
        }
        guard hasFacts else { throw OnchainWalletNotOpen() }
        return current
    }

    func sync() async throws {
        calls.append("sync")
        await syncHold?.wait()
        if supersededSyncs > 0 {
            supersededSyncs -= 1
            onSuperseded()
            throw OnchainWalletError.SyncSuperseded
        }
        if let syncError {
            throw syncError
        }
        current = .starter(
            completeOnce: current.completeOnce || !current.scanOwed, scanOwed: current.scanOwed, importOwed: current.importOwed,
            syncOwed: current.syncOwed && !syncPays,
            isRestored: current.isRestored
        )
        onSyncEnd?()
    }

    func runOwedScan() async throws -> Bool {
        calls.append("scan")
        scanTimes.append(clock.now)
        await scanHold?.wait()
        defer { onScanEnd?() }
        if let scanError {
            throw scanError
        }
        guard scanRuns else { return false }
        if scanPays {
            current = .starter(importOwed: current.importOwed, syncOwed: current.syncOwed, isRestored: current.isRestored)
        }
        return true
    }

    func importLdkIndexes(reread: Bool) {
        calls.append(reread ? "reread" : "import")
    }

    func waitForRunningImport() -> Bool {
        guard runningImports > 0 else { return false }
        calls.append("wait")
        runningImports -= 1
        onImportEnd?()
        return true
    }

    func applyReservations() {
        calls.append("reservations")
        onApplyReservations?()
    }

    func extendWatchOnlyLookAhead() {
        calls.append("ahead")
    }

    /// The calls made before each look for paid addresses.
    private(set) var callsBeforePaidLooks: [[String]] = []
    var onPaidLook: (@Sendable () async -> Void)?

    func recordPaidIndexes() async {
        callsBeforePaidLooks.append(calls)
        await onPaidLook?()
    }

    func serverUrl() -> String {
        server
    }

    func addressBalanceSats(address _: String, electrumUrl: String) async -> UInt64 {
        calls.append("balance")
        balanceServers.append(electrumUrl)
        if !addressHolds.isEmpty {
            await addressHolds.removeFirst().wait()
        }
        return addressSats
    }

    func monitoredAddressTypes() async -> [Bitkit.AddressType] {
        calls.append("types")
        await typesHold?.wait()
        return types
    }

    func setPrimaryAddressType(_ type: Bitkit.AddressType) {
        types = [type] + types.filter { $0 != type }
    }

    func addMonitoredAddressType(_ type: Bitkit.AddressType) {
        types.append(type)
    }
}
