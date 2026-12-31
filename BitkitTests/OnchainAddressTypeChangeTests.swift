@testable import Bitkit
import enum BitkitCore.OnchainWalletError
import LDKNode
import XCTest

/// The order in which the on-chain wallet, the setting and the running node change, and what a failure leaves. The wallet
/// must always have every type the node has, which pays closed channels to its own addresses.
@MainActor
final class OnchainAddressTypeChangeTests: XCTestCase {
    private struct Refused: Error {}

    private let settings = SettingsViewModel.shared
    private let wallet = ObservingBackend()
    private let node = ObservingBackend()
    private var steps: [String] = []
    /// Fails the step with this name, as "wallet add taproot".
    private var failures: [String: Error] = [:]
    /// What the unconfirmed payments spend, nil when it cannot be read.
    private var spent: OnchainSpentTypes? = OnchainSpentTypes()
    private var told: [AddressScriptType] = []
    /// What the look has loaded, nil when it is not owed or not ready, and what it told.
    private var look: OnchainOffTypesLook?
    private var toldFound: [[AddressScriptType]] = []

    override func setUp() {
        super.setUp()
        snapshotAppDefaultsDomain()
        settings.resetToDefaults()
        settings.addressTypesToMonitor = [.nativeSegwit]
        wallet.typeBalances = [.nativeSegwit: 0, .taproot: 0, .legacy: 0]
        wallet.monitored = nil
        wallet.monitoredError = nil
        wallet.onMonitored = nil
        wallet.onTypeChange = { [weak self] in try self?.step("wallet \($0)") }
        node.onTypeChange = { [weak self] in try self?.step("node \($0)") }
        settings.addressTypeWork = OnchainAddressTypeWork(
            wallet: { [wallet] in wallet }, node: node, hasNode: { true }, isDoneWithChannels: { true }, isNodeStarting: { false },
            isHistoryComplete: { true },
            recordedSpentTypes: { [weak self] _ in
                guard let spent = self?.spent else { throw Refused() }
                return spent
            },
            spentTypes: { [weak self] _ in
                guard let spent = self?.spent else { throw Refused() }
                return spent
            },
            offTypesLook: { [weak self] in self?.look },
            endOffTypesLook: { [weak self] in
                try self?.step("end look")
                self?.look = nil
            },
            showsToasts: { true },
            tellTypeReturned: { [weak self] in self?.told.append($0) },
            tellTypesFound: { [weak self] in self?.toldFound.append($0) },
            accountAdded: { [weak self] in self?.steps.append("look") }
        )
        addTeardownBlock { @MainActor in
            SettingsViewModel.shared.addressTypeWork = OnchainAddressTypeWork()
            SettingsViewModel.shared.resetToDefaults()
        }
    }

    /// Each step with the setting as it is then.
    private func step(_ name: String) throws {
        steps.append("\(name), \(saved)")
        if let error = failures[name] {
            throw error
        }
    }

    private var saved: String {
        settings.addressTypesToMonitor.map(\.stringValue).joined(separator: "+")
    }

    // MARK: - Monitoring

    func testATypeIsAddedToTheWalletThenSavedThenTheNodeFollows() async {
        let isDone = await settings.setMonitoring(.taproot, enabled: true) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(steps, ["wallet add taproot, nativeSegwit", "node add taproot, nativeSegwit+taproot", "look"])
    }

    func testATypeIsRemovedFromTheWalletLast() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        let isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(steps, ["node remove taproot, nativeSegwit", "wallet remove taproot, nativeSegwit"])
    }

    /// Lightning needs it.
    func testNativeSegwitCannotBeSwitchedOff() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        settings.selectedAddressType = .taproot
        let isDone = await settings.setMonitoring(.nativeSegwit, enabled: false) == .done
        XCTAssertFalse(isDone)
        XCTAssertEqual(steps, [])
        XCTAssertEqual(saved, "nativeSegwit+taproot")
    }

    func testTheSelectedTypeCannotBeSwitchedOff() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        settings.selectedAddressType = .taproot
        let isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertFalse(isDone)
        XCTAssertEqual(steps, [])
        XCTAssertEqual(saved, "nativeSegwit+taproot")
    }

    func testAnAddThatFailsLeavesEverythingAsItWas() async {
        failures = ["wallet add taproot": Refused()]
        wallet.monitored = [.nativeSegwit]
        let isDone = await settings.setMonitoring(.taproot, enabled: true) == .done
        XCTAssertFalse(isDone)
        XCTAssertEqual(steps, ["wallet add taproot, nativeSegwit"])
        XCTAssertEqual(saved, "nativeSegwit")
        XCTAssertTrue(settings.lastAddressTypeError is Refused)
    }

    /// bitkit-core loads the type first, and the service can fail after that.
    func testATypeTheWalletLoadedBeforeItFailedStays() async {
        failures = ["wallet add taproot": Refused()]
        for has in [[.nativeSegwit, .taproot], nil] as [[Bitkit.AddressType]?] {
            steps = []
            settings.addressTypesToMonitor = [.nativeSegwit]
            wallet.monitored = has
            let change = await settings.setMonitoring(.taproot, enabled: true)
            XCTAssertEqual(change, .failed)
            XCTAssertTrue(settings.lastAddressTypeError is Refused)
            XCTAssertEqual(saved, "nativeSegwit+taproot")
            XCTAssertEqual(steps, ["wallet add taproot, nativeSegwit", "look"])
        }
    }

    /// The setting can get a type back while another one is switched off.
    func testASwitchOffThatFailsDropsNoOtherType() async {
        for balance in [0, 1] as [UInt64] {
            settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            wallet.typeBalances[.taproot] = 0
            node.onTypeChange = { [weak self] _ in
                self?.settings.ensureMonitoring(.legacy)
                self?.wallet.typeBalances[.taproot] = balance
                if balance == 0 {
                    throw Refused()
                }
            }
            let change = await settings.setMonitoring(.taproot, enabled: false)
            XCTAssertEqual(change, .failed)
            XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot, .legacy], "balance \(balance)")
        }
    }

    func testNoChangeBeginsWhileTheCleanupOfARestoreRuns() async {
        // Clears the error of an earlier change
        _ = await settings.setMonitoring(.nativeSegwit, enabled: true)
        XCTAssertNil(settings.lastAddressTypeError)
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        var reads = 0
        var changes: [AddressTypeChange] = []
        var errors: [Error?] = []
        wallet.onBalance = { [weak self] in
            reads += 1
            // The second one is after the node let go of the type
            guard reads == 2, let settings = self?.settings else { return }
            await changes.append(settings.updateAddressType(.taproot))
            errors.append(settings.lastAddressTypeError)
            await changes.append(settings.setMonitoring(.taproot, enabled: true))
            errors.append(settings.lastAddressTypeError)
        }
        let isDone = await settings.pruneEmptyAddressTypesAfterRestore()
        XCTAssertTrue(isDone)
        XCTAssertEqual(changes, [.failed, .failed])
        XCTAssertTrue(errors.allSatisfy { $0 is AddressTypeChangeRunning })
        XCTAssertEqual(saved, "nativeSegwit")
        XCTAssertEqual(steps, ["node remove taproot, nativeSegwit", "wallet remove taproot, nativeSegwit"])
        XCTAssertFalse(settings.isChangingAddressType)
    }

    /// The sync has no time limit, and the switches would stay off as long.
    func testAChangeGoesThroughWhileTheLastSyncOfTheCleanupHangs() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        var syncs = 0
        var change: AddressTypeChange?
        wallet.onSync = { [weak self] in
            syncs += 1
            // The third sync is the last of the cleanup and ends only after the change
            guard syncs == 3, let settings = self?.settings else { return }
            change = await settings.setMonitoring(.legacy, enabled: true)
        }
        let isDone = await settings.pruneEmptyAddressTypesAfterRestore()
        XCTAssertTrue(isDone)
        XCTAssertEqual(change, .done)
        XCTAssertEqual(syncs, 4)
        XCTAssertEqual(saved, "nativeSegwit+legacy")
    }

    /// The money of a closed channel is in the balance only after a sync that began when the node was done with it.
    func testTheCleanupOfARestoreReadsTheBalancesAfterTheSyncThatFindsTheMoneyOfAChannel() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        var syncs = 0
        wallet.onSync = { [weak self] in
            syncs += 1
            if syncs == 2 {
                self?.wallet.typeBalances[.taproot] = 700
            }
        }
        let isDone = await settings.pruneEmptyAddressTypesAfterRestore()
        XCTAssertTrue(isDone)
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertEqual(steps, [])
    }

    func testTheCleanupOfARestoreWaitsWhenItsSyncFailsOrAChannelClosesMeanwhile() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        wallet.syncError = Refused()
        var isDone = await settings.pruneEmptyAddressTypesAfterRestore()
        XCTAssertFalse(isDone)

        wallet.syncError = nil
        let closes: @MainActor () -> Void = { [weak self] in self?.settings.addressTypeWork.isDoneWithChannels = { false } }
        for place in ["sync", "balance"] {
            settings.addressTypeWork.isDoneWithChannels = { true }
            wallet.onSync = place == "sync" ? { closes() } : nil
            wallet.onBalance = place == "balance" ? { closes() } : nil
            isDone = await settings.pruneEmptyAddressTypesAfterRestore()
            XCTAssertFalse(isDone, place)
        }
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertEqual(steps, [])
        XCTAssertFalse(settings.isChangingAddressType)
    }

    func testTheUserCanChangeTheTypesWhileTheCleanupSyncs() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        var syncs = 0
        var change: AddressTypeChange?
        wallet.onSync = { [weak self] in
            syncs += 1
            guard syncs == 1, let self else { return }
            XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot), "The cleanup has removed nothing yet")
            wallet.typeBalances[.legacy] = 900
            change = await settings.setMonitoring(.legacy, enabled: true)
        }
        let isDone = await settings.pruneEmptyAddressTypesAfterRestore()
        XCTAssertTrue(isDone)
        XCTAssertEqual(change, .done)
        XCTAssertEqual(saved, "nativeSegwit+legacy")
    }

    func testTheNodeIsDoneWithChannelsOnlyWhenNothingOfThemIsLeft() {
        func balances(_ claims: [LightningBalance] = [], _ sweeps: [PendingSweepBalance] = []) -> BalanceDetails {
            BalanceDetails(
                totalOnchainBalanceSats: 0, spendableOnchainBalanceSats: 0, totalAnchorChannelsReserveSats: 0,
                totalLightningBalanceSats: 0, lightningBalances: claims, pendingBalancesFromChannelClosures: sweeps
            )
        }
        let claim = LightningBalance.counterpartyRevokedOutputClaimable(channelId: "a", counterpartyNodeId: "b", amountSatoshis: 1)
        let sweep = PendingSweepBalance.pendingBroadcast(channelId: "a", amountSatoshis: 1)
        XCTAssertTrue(OnchainAddressTypeWork.isDoneWithChannels([], balances()))
        XCTAssertFalse(OnchainAddressTypeWork.isDoneWithChannels([], balances([claim])))
        XCTAssertFalse(OnchainAddressTypeWork.isDoneWithChannels([], balances([], [sweep])))
        XCTAssertFalse(OnchainAddressTypeWork.isDoneWithChannels([], nil))
        XCTAssertFalse(OnchainAddressTypeWork.isDoneWithChannels(nil, balances()))
    }

    /// The server can take as long as it wants to answer, and the change is made by then.
    func testTheNextTypeCanBeSwitchedWhileTheSyncOfAChangeHangs() async {
        for enabled in [true, false] {
            settings.addressTypesToMonitor = enabled ? [.nativeSegwit] : [.nativeSegwit, .taproot]
            var syncs = 0
            var next: AddressTypeChange?
            wallet.onSync = { [weak self] in
                syncs += 1
                guard syncs == 1, let settings = self?.settings else { return }
                XCTAssertFalse(settings.isChangingAddressType)
                next = await settings.setMonitoring(.legacy, enabled: true)
            }
            let change = await settings.setMonitoring(.taproot, enabled: enabled)
            XCTAssertEqual(change, .done)
            XCTAssertEqual(next, .done)
            XCTAssertEqual(syncs, 2)
            XCTAssertEqual(saved, enabled ? "nativeSegwit+taproot+legacy" : "nativeSegwit+legacy")
            XCTAssertFalse(settings.isChangingAddressType)
        }
    }

    /// A channel opened while Taproot was selected pays its close there.
    func testTheCleanupOfARestoreKeepsEveryTypeWhileTheNodeHasAChannel() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        settings.addressTypeWork.isDoneWithChannels = { false }
        var isDone = await settings.pruneEmptyAddressTypesAfterRestore()
        XCTAssertFalse(isDone, "It is asked again")
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertEqual(steps, [])

        settings.addressTypeWork.isDoneWithChannels = { true }
        isDone = await settings.pruneEmptyAddressTypesAfterRestore()
        XCTAssertTrue(isDone)
        XCTAssertEqual(saved, "nativeSegwit")
    }

    func testTheCleanupOfARestoreKeepsATypeTheSettingGotBack() async {
        for isSelected in [false, true] {
            settings.selectedAddressType = .nativeSegwit
            settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            steps = []
            node.onTypeChange = { [weak self] in
                try self?.step("node \($0)")
                if isSelected {
                    self?.settings.selectedAddressType = .taproot
                } else {
                    self?.settings.ensureMonitoring(.taproot)
                }
            }
            _ = await settings.pruneEmptyAddressTypesAfterRestore()
            XCTAssertEqual(saved, "nativeSegwit+taproot", "selected: \(isSelected)")
            XCTAssertEqual(steps, ["node remove taproot, nativeSegwit"], "selected: \(isSelected)")
        }
    }

    func testAWipeDuringALookIntoTheWalletLeavesTheNextWalletAlone() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        // The look before a change, and the one after the way back
        for (look, stepCount) in [(1, 0), (2, 3)] {
            isSame.value = true
            steps = []
            settings.selectedAddressType = .nativeSegwit
            settings.addressTypesToMonitor = [.nativeSegwit]
            failures = ["node primary taproot": Refused()]
            var looks = 0
            wallet.onMonitored = { [weak self] in
                looks += 1
                if looks == look {
                    self?.replaceWallet(isSame)
                }
            }
            let change = await settings.updateAddressType(.taproot)
            XCTAssertEqual(change, .stopped)
            XCTAssertNil(settings.lastAddressTypeError)
            assertNextWalletIsUntouched("look \(look)")
            XCTAssertEqual(steps.count, stepCount, "\(steps)")
        }

        // Switching on: before the wallet is asked, and after it failed
        for (look, stepCount) in [(1, 0), (2, 1)] {
            isSame.value = true
            steps = []
            settings.addressTypesToMonitor = [.nativeSegwit]
            failures = ["wallet add taproot": Refused()]
            var looks = 0
            wallet.onMonitored = { [weak self] in
                looks += 1
                if looks == look {
                    self?.replaceWallet(isSame, types: [.nativeSegwit, .legacy])
                }
            }
            let change = await settings.setMonitoring(.taproot, enabled: true)
            XCTAssertEqual(change, .stopped)
            XCTAssertNil(settings.lastAddressTypeError)
            XCTAssertEqual(saved, "nativeSegwit+legacy")
            XCTAssertEqual(steps.count, stepCount, "\(steps)")
        }
    }

    func testAWipeDuringTheSecondBalanceReadLeavesTheNextWalletAlone() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        for balance in [0, 1, nil] as [UInt64?] {
            for cleansUp in [false, true] {
                let message = "balance \(String(describing: balance)), cleanup: \(cleansUp)"
                isSame.value = true
                steps = []
                settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
                wallet.typeBalances[.taproot] = 0
                var reads = 0
                wallet.onBalance = { [weak self] in
                    reads += 1
                    guard reads == 2 else { return }
                    self?.wallet.typeBalances[.taproot] = balance
                    self?.replaceWallet(isSame, types: [.nativeSegwit, .legacy])
                }
                if cleansUp {
                    let isDone = await settings.pruneEmptyAddressTypesAfterRestore()
                    XCTAssertFalse(isDone, message)
                } else {
                    let change = await settings.setMonitoring(.taproot, enabled: false)
                    XCTAssertEqual(change, .stopped, message)
                }
                XCTAssertNil(settings.lastAddressTypeError, message)
                XCTAssertEqual(saved, "nativeSegwit+legacy", message)
                XCTAssertEqual(steps, ["node remove taproot, nativeSegwit"], message)
            }
        }
    }

    /// It reads the setting at its next start. Until then the type can be switched off again.
    func testATypeOnlyTheNodeRefusesIsAdded() async {
        failures = [
            "node add taproot": Refused(), "node remove taproot": Bitkit.AppError(error: NodeError.AddressTypeNotMonitored(message: "")),
        ]
        var change = await settings.setMonitoring(.taproot, enabled: true)
        XCTAssertEqual(change, .done)
        XCTAssertNil(settings.lastAddressTypeError)
        XCTAssertEqual(steps, ["wallet add taproot, nativeSegwit", "node add taproot, nativeSegwit+taproot", "look"])
        XCTAssertEqual(saved, "nativeSegwit+taproot")

        change = await settings.setMonitoring(.taproot, enabled: false)
        XCTAssertEqual(change, .done)
        XCTAssertEqual(saved, "nativeSegwit")
    }

    func testARemovalTheNodeRefusesKeepsTheTypeInTheWallet() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        failures = ["node remove taproot": Refused()]
        let isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertFalse(isDone)
        XCTAssertEqual(steps, ["node remove taproot, nativeSegwit"])
        XCTAssertEqual(saved, "nativeSegwit+taproot")
    }

    /// One type too many costs a little sync and hides nothing.
    func testARemovalTheWalletRefusesIsDoneAnyway() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        failures = ["wallet remove taproot": Refused()]
        let isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(saved, "nativeSegwit")
    }

    func testAnAnswerThatNothingChangedIsNoFailure() async {
        failures = [
            "wallet add taproot": OnchainWalletError.AddressTypeAlreadyMonitored,
            "node add taproot": NodeError.AddressTypeAlreadyMonitored(message: ""),
        ]
        var isDone = await settings.setMonitoring(.taproot, enabled: true) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(saved, "nativeSegwit+taproot")

        // The node stopped meanwhile: it reads the setting when it starts
        failures = ["node remove taproot": Bitkit.AppError(error: NodeError.NotRunning(message: ""))]
        isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(saved, "nativeSegwit")
    }

    func testAStoppedNodeIsNotAsked() async {
        settings.addressTypeWork.hasNode = { false }
        let isDone = await settings.setMonitoring(.taproot, enabled: true) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(steps, ["wallet add taproot, nativeSegwit", "look"])
    }

    /// The node may have read the old types, and would keep one the wallet no longer has.
    func testNoTypeChangesWhileTheNodeStarts() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .legacy]
        // Not for ever, so that a change that waits for the node ends
        var asked = 0
        settings.addressTypeWork.isNodeStarting = {
            asked += 1
            return asked <= 20
        }
        let changes: [@MainActor () async -> Bool] = [
            { await self.settings.setMonitoring(.taproot, enabled: true) == .done },
            { await self.settings.setMonitoring(.legacy, enabled: false) == .done },
            { await self.settings.updateAddressType(.taproot) == .done }, { await self.settings.pruneEmptyAddressTypesAfterRestore() },
        ]
        for change in changes {
            let isDone = await change()
            XCTAssertFalse(isDone)
            XCTAssertTrue(settings.lastAddressTypeError is AddressTypeNodeStarting)
        }
        XCTAssertNotNil(settings.lastAddressTypeError.flatMap(OnchainReadiness.refusalText))
        XCTAssertEqual(steps, [])
        XCTAssertEqual(saved, "nativeSegwit+legacy")
        XCTAssertEqual(settings.selectedAddressType, .nativeSegwit)
        XCTAssertFalse(settings.isChangingAddressType)
    }

    /// It has read the setting from before the change, and takes the change once it runs.
    func testANodeThatBeganToStartDuringTheChangeFollowsOnceItStarted() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        var asked = 0
        var isUp = false
        settings.addressTypeWork.hasNode = { isUp }
        settings.addressTypeWork.isNodeStarting = {
            asked += 1
            // Not at the first question, before the change; then for two more
            isUp = asked > 3
            return asked == 2 || asked == 3
        }
        let isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(steps, ["node remove taproot, nativeSegwit", "wallet remove taproot, nativeSegwit"])
    }

    /// A screen that closes does not stop half way.
    func testARemovalWhoseCallerIsCancelledWhileTheNodeStartsIsDone() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        var asked = 0
        var change: Task<Bool, Never>?
        settings.addressTypeWork.isNodeStarting = {
            asked += 1
            if asked == 2 {
                change?.cancel()
            }
            return asked == 2 || asked == 3
        }
        change = Task { await self.settings.setMonitoring(.taproot, enabled: false) == .done }
        let isDone = await change?.value
        XCTAssertEqual(isDone, true)
        XCTAssertEqual(steps, ["node remove taproot, nativeSegwit", "wallet remove taproot, nativeSegwit"])
        XCTAssertEqual(saved, "nativeSegwit")
        XCTAssertFalse(settings.isChangingAddressType)
    }

    /// Whatever the node has read, the wallet keeps every type the node may have.
    func testANodeWhoseStartHangsHoldsNoChangeForLong() async {
        func hangAfterTheFirstQuestion() {
            var asked = 0
            settings.addressTypeWork.isNodeStarting = {
                asked += 1
                return asked > 1
            }
        }
        // The wallet has it, so nobody waits
        settings.addressTypeWork.nodeStartLimit = .seconds(30)
        hangAfterTheFirstQuestion()
        let begin = ContinuousClock.now
        var isDone = await settings.setMonitoring(.taproot, enabled: true) == .done
        XCTAssertTrue(isDone)
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(10))
        XCTAssertEqual(steps, ["wallet add taproot, nativeSegwit", "look"])
        XCTAssertEqual(saved, "nativeSegwit+taproot")

        steps = []
        settings.addressTypeWork.nodeStartLimit = .milliseconds(200)
        hangAfterTheFirstQuestion()
        isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertFalse(isDone)
        XCTAssertTrue(settings.lastAddressTypeError is AddressTypeNodeStarting)
        XCTAssertEqual(steps, [])
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertFalse(settings.isChangingAddressType)
    }

    func testAClosedWalletLeavesTheSetting() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .legacy]
        failures = ["wallet add taproot": OnchainWalletNotOpen(), "wallet primary taproot": OnchainWalletNotOpen()]
        wallet.monitoredError = OnchainWalletNotOpen()
        settings.addressTypeWork.isHistoryComplete = { throw OnchainWalletNotOpen() }
        let results = await [
            settings.setMonitoring(.taproot, enabled: true), settings.setMonitoring(.legacy, enabled: false),
            settings.updateAddressType(.taproot),
        ]
        XCTAssertEqual(results, [.failed, .failed, .failed])
        XCTAssertEqual(saved, "nativeSegwit+legacy")
        XCTAssertEqual(settings.selectedAddressType, .nativeSegwit)
        XCTAssertFalse(steps.contains { $0.hasPrefix("node") }, "\(steps)")
    }

    /// A payment to the type may still be found.
    func testNoTypeIsSwitchedOffBeforeTheHistoryIsComplete() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        settings.addressTypeWork.isHistoryComplete = { false }
        let isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertFalse(isDone)
        XCTAssertEqual(steps, [])
        XCTAssertTrue(settings.lastAddressTypeError is OnchainWalletScanOwed)
    }

    func testATypeWithMoneyIsNotSwitchedOff() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        wallet.typeBalances[.taproot] = 1
        let isDone = await settings.setMonitoring(.taproot, enabled: false) == .done
        XCTAssertFalse(isDone)
        XCTAssertEqual(steps, [])
    }

    func testATypeWhoseCoinsAnUnconfirmedPaymentSpendsIsNotSwitchedOff() async {
        for spent in [OnchainSpentTypes(inUse: [.taproot]), OnchainSpentTypes(isComplete: false), nil] as [OnchainSpentTypes?] {
            settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            self.spent = spent
            let change = await settings.setMonitoring(.taproot, enabled: false)
            XCTAssertEqual(change, .failed)
            XCTAssertEqual(steps, [])
            XCTAssertEqual(saved, "nativeSegwit+taproot")
            if let spent {
                let failure = settings.monitoringFailure(.taproot, enabled: false)
                XCTAssertEqual(failure.title, t("settings__adv__addr_type_cannot_disable_title"))
                // The screen does not say that a payment uses the type when only a coin could not be read
                let text = spent.isComplete ? "settings__adv__addr_type_in_use" : "settings__adv__addr_type_unverified"
                XCTAssertEqual(failure.description, t(text))
            }
            let isPruned = await settings.pruneEmptyAddressTypesAfterRestore()
            XCTAssertFalse(isPruned, "asked again until the payment is settled")
            XCTAssertEqual(steps, [])
            XCTAssertEqual(saved, "nativeSegwit+taproot")
        }
        spent = OnchainSpentTypes(inUse: [.legacy], returned: [.legacy])
        let change = await settings.setMonitoring(.taproot, enabled: false)
        XCTAssertEqual(change, .done, "another type")
    }

    func testAPaymentThatGoesOutWhileTheNodeLetsGoOfItsTypeKeepsTheTypeOn() async {
        for next in [OnchainSpentTypes(inUse: [.taproot]), nil] as [OnchainSpentTypes?] {
            for isPrune in [false, true] {
                steps = []
                settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
                spent = OnchainSpentTypes()
                node.onTypeChange = { [weak self] in
                    try self?.step("node \($0)")
                    self?.spent = next
                }
                if isPrune {
                    let isDone = await settings.pruneEmptyAddressTypesAfterRestore()
                    XCTAssertFalse(isDone, "asked again until the payment is settled")
                } else {
                    let change = await settings.setMonitoring(.taproot, enabled: false)
                    XCTAssertEqual(change, .failed)
                }
                XCTAssertEqual(steps, ["node remove taproot, nativeSegwit"], "the wallet keeps it")
                XCTAssertEqual(saved, "nativeSegwit+taproot")
                XCTAssertFalse(settings.isChangingAddressType)
            }
        }
    }

    func testATypeThatGotCoinsBackIsTurnedOnAgainAndToldOnce() async {
        // Also beside a coin whose type is not known
        spent = OnchainSpentTypes(inUse: [.taproot, .legacy], returned: [.taproot], isComplete: false)
        await settings.monitorReturnedTypes()
        XCTAssertEqual(steps, ["wallet add taproot, nativeSegwit", "node add taproot, nativeSegwit+taproot", "look"])
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertEqual(told, [.taproot])

        await settings.monitorReturnedTypes()
        XCTAssertEqual(told, [.taproot])
        XCTAssertEqual(steps.count, 3)
    }

    func testATypeThatIsOnAgainIsToldOnceAToastCanBeSeen() async {
        spent = OnchainSpentTypes(inUse: [.taproot], returned: [.taproot])
        settings.addressTypeWork.showsToasts = { false }
        await settings.monitorReturnedTypes()
        await settings.monitorReturnedTypes()
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertEqual(told, [])

        settings.addressTypeWork.showsToasts = { true }
        // Also when nothing can be read then
        spent = nil
        await settings.monitorReturnedTypes()
        await settings.monitorReturnedTypes()
        XCTAssertEqual(told, [.taproot])
    }

    func testATypeOfTheWalletBeforeIsNotToldForTheNextOne() async {
        spent = OnchainSpentTypes(inUse: [.taproot], returned: [.taproot])
        settings.addressTypeWork.showsToasts = { false }
        await settings.monitorReturnedTypes()
        settings.resetToDefaults()
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        settings.addressTypeWork.showsToasts = { true }
        await settings.monitorReturnedTypes()
        XCTAssertEqual(told, [])
    }

    func testATypeIsTurnedOnAgainAfterALaterSyncWhenAChangeRunsOrTheFirstTryFails() async {
        spent = OnchainSpentTypes(inUse: [.taproot], returned: [.taproot])
        settings.isChangingAddressType = true
        await settings.monitorReturnedTypes()
        XCTAssertEqual(steps, [])
        XCTAssertNil(settings.lastAddressTypeError, "the change of the user keeps its own error")
        settings.isChangingAddressType = false

        settings.addressTypeWork.isNodeStarting = { true }
        await settings.monitorReturnedTypes()
        XCTAssertEqual(steps, [])
        settings.addressTypeWork.isNodeStarting = { false }

        let returned = spent
        spent = nil
        await settings.monitorReturnedTypes()
        XCTAssertEqual(steps, [])
        spent = returned

        failures = ["wallet add taproot": Refused()]
        wallet.monitored = [.nativeSegwit]
        await settings.monitorReturnedTypes()
        XCTAssertEqual(told, [])
        XCTAssertEqual(saved, "nativeSegwit")

        failures = [:]
        await settings.monitorReturnedTypes()
        XCTAssertEqual(told, [.taproot])
        XCTAssertEqual(saved, "nativeSegwit+taproot")
    }

    func testATypeTheWalletLoadedBeforeItsReturnFailedIsToldToo() async {
        spent = OnchainSpentTypes(inUse: [.taproot], returned: [.taproot])
        failures = ["wallet add taproot": Refused()]
        wallet.monitored = [.nativeSegwit, .taproot]
        await settings.monitorReturnedTypes()
        await settings.monitorReturnedTypes()
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertEqual(told, [.taproot])
    }

    func testATypeOfAWalletThatIsWipedIsNotTurnedOnForTheNextOne() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        settings.addressTypeWork.recordedSpentTypes = { _ in
            isSame.value = false
            return OnchainSpentTypes(inUse: [.taproot], returned: [.taproot])
        }
        await settings.monitorReturnedTypes()
        XCTAssertEqual(steps, [])
        XCTAssertEqual(told, [])
        XCTAssertEqual(saved, "nativeSegwit")
    }

    // MARK: - The look at the types that are off

    func testTheLookTurnsOnWhatIsInUseAndTellsItOnce() async {
        look = OnchainOffTypesLook(types: [.taproot, .nestedSegwit, .legacy], beganAt: Date())
        wallet.typeBalances = [.nativeSegwit: 0, .taproot: 0, .nestedSegwit: 5, .legacy: 0]
        spent = OnchainSpentTypes(inUse: [.taproot])
        await settings.lookAtOffTypes()
        XCTAssertEqual(steps, [
            "wallet add taproot, nativeSegwit", "node add taproot, nativeSegwit+taproot", "look",
            "wallet add nestedSegwit, nativeSegwit+taproot", "node add nestedSegwit, nativeSegwit+taproot+nestedSegwit", "look",
            "end look, nativeSegwit+taproot+nestedSegwit",
        ])
        XCTAssertEqual(toldFound, [[.taproot, .nestedSegwit]])
        XCTAssertEqual(told, [])

        await settings.lookAtOffTypes()
        XCTAssertEqual(toldFound.count, 1)
    }

    func testTheLookLeavesAnUnusedTypeOffAndTellsNothing() async {
        look = OnchainOffTypesLook(types: [.taproot], beganAt: Date())
        await settings.lookAtOffTypes()
        XCTAssertEqual(steps, ["end look, nativeSegwit"])
        XCTAssertEqual(toldFound, [])

        // Also when there was nothing to look at
        look = OnchainOffTypesLook(types: [])
        await settings.lookAtOffTypes()
        XCTAssertEqual(steps, ["end look, nativeSegwit", "end look, nativeSegwit"])
    }

    func testTheLookTurnsOnWhatItCannotRead() async {
        let cases: [(OnchainSpentTypes?, UInt64?)] = [(OnchainSpentTypes(isComplete: false), 0), (nil, 0), (OnchainSpentTypes(), nil)]
        for (index, (spent, balance)) in cases.enumerated() {
            settings.addressTypesToMonitor = [.nativeSegwit]
            look = OnchainOffTypesLook(types: [.taproot], beganAt: Date())
            self.spent = spent
            wallet.typeBalances[.taproot] = balance
            await settings.lookAtOffTypes()
            XCTAssertEqual(saved, "nativeSegwit+taproot", "\(index)")
            XCTAssertNil(look)
        }
    }

    func testTheLookStaysOwedUntilEveryTypeIsOn() async {
        look = OnchainOffTypesLook(types: [.taproot], beganAt: Date())
        wallet.typeBalances[.taproot] = 1
        settings.isChangingAddressType = true
        await settings.lookAtOffTypes()
        settings.isChangingAddressType = false
        settings.addressTypeWork.isNodeStarting = { true }
        await settings.lookAtOffTypes()
        settings.addressTypeWork.isNodeStarting = { false }
        XCTAssertEqual(steps, [])

        failures = ["wallet add taproot": Refused()]
        wallet.monitored = [.nativeSegwit]
        await settings.lookAtOffTypes()
        XCTAssertEqual(steps, ["wallet add taproot, nativeSegwit"])
        XCTAssertNotNil(look)
        XCTAssertEqual(toldFound, [])

        failures = [:]
        await settings.lookAtOffTypes()
        XCTAssertNil(look)
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertEqual(toldFound, [[.taproot]])
    }

    func testALookThatCannotEndIsRepeatedAndTellsOnce() async {
        look = OnchainOffTypesLook(types: [.taproot], beganAt: Date())
        wallet.typeBalances[.taproot] = 1
        failures = ["end look": Refused()]
        await settings.lookAtOffTypes()
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertNotNil(look)

        // The type that is on now is no longer one of the look
        look = OnchainOffTypesLook(types: [])
        failures = [:]
        await settings.lookAtOffTypes()
        await settings.lookAtOffTypes()
        XCTAssertEqual(toldFound, [[.taproot]])
        XCTAssertNil(look)
    }

    func testWhatTheLookFoundIsToldOnceAToastCanBeSeenAlsoAfterARestart() async {
        look = OnchainOffTypesLook(types: [.taproot], beganAt: Date())
        wallet.typeBalances[.taproot] = 1
        settings.addressTypeWork.showsToasts = { false }
        await settings.lookAtOffTypes()
        XCTAssertEqual(toldFound, [])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: "addressTypesFoundToTell"), ["taproot"])

        settings.addressTypeWork.showsToasts = { true }
        await settings.lookAtOffTypes()
        await settings.lookAtOffTypes()
        XCTAssertEqual(toldFound, [[.taproot]])
    }

    func testATypeTheLookFoundIsNotToldWhenItIsOffAgainOrTheWalletIsGone() async {
        for isWiped in [false, true] {
            settings.addressTypesToMonitor = [.nativeSegwit]
            look = OnchainOffTypesLook(types: [.taproot], beganAt: Date())
            wallet.typeBalances[.taproot] = 1
            settings.addressTypeWork.showsToasts = { false }
            await settings.lookAtOffTypes()
            if isWiped {
                settings.resetToDefaults()
                settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            } else {
                settings.addressTypesToMonitor = [.nativeSegwit]
            }
            settings.addressTypeWork.showsToasts = { true }
            await settings.lookAtOffTypes()
            XCTAssertEqual(toldFound, [], "\(isWiped)")
        }
    }

    /// A payment this app sent and the network dropped has its own rule and its own text.
    func testATypeThatGotCoinsBackIsToldOnceAlsoBesideTheLook() async {
        look = OnchainOffTypesLook(types: [.taproot], beganAt: Date())
        wallet.typeBalances[.taproot] = 1
        spent = OnchainSpentTypes(inUse: [.taproot], returned: [.taproot])
        await settings.monitorReturnedTypes()
        look = OnchainOffTypesLook(types: [])
        await settings.lookAtOffTypes()
        XCTAssertEqual(told, [.taproot])
        XCTAssertEqual(toldFound, [])
    }

    func testATypeOfAWalletThatIsWipedDuringTheLookIsNotTurnedOnForTheNextOne() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        look = OnchainOffTypesLook(types: [.taproot], beganAt: Date())
        settings.addressTypeWork.spentTypes = { _ in
            isSame.value = false
            return OnchainSpentTypes(inUse: [.taproot])
        }
        await settings.lookAtOffTypes()
        XCTAssertEqual(steps, [])
        XCTAssertEqual(toldFound, [])
        XCTAssertNil(UserDefaults.standard.stringArray(forKey: "addressTypesFoundToTell"))
    }

    func testATypeThatGotMoneyWhileTheNodeLetGoOfItStaysOn() async {
        for balance in [1, nil] as [UInt64?] {
            steps = []
            settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            wallet.typeBalances[.taproot] = 0
            node.onTypeChange = { [weak self] in
                try self?.step("node \($0)")
                self?.wallet.typeBalances[.taproot] = balance
            }
            let change = await settings.setMonitoring(.taproot, enabled: false)
            XCTAssertEqual(change, .failed)
            XCTAssertEqual(saved, "nativeSegwit+taproot")
            XCTAssertEqual(steps, ["node remove taproot, nativeSegwit"], "The wallet keeps it")
            XCTAssertEqual(settings.lastAddressTypeError == nil, balance != nil, "Only an unreadable balance is an error")
        }
    }

    // MARK: - The selected type

    func testTheSelectedTypeChangesInTheWalletThenIsSavedThenTheNodeFollows() async {
        var selected: [Bitkit.AddressType] = []
        node.onTypeChange = { [weak self] in
            selected.append(SettingsViewModel.shared.selectedAddressType)
            try self?.step("node \($0)")
        }
        let isDone = await settings.updateAddressType(.taproot) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(steps, ["wallet primary taproot, nativeSegwit", "node primary taproot, nativeSegwit+taproot", "look"])
        XCTAssertEqual(selected, [.taproot])
        XCTAssertEqual(settings.selectedAddressType, .taproot)
    }

    /// Change of a payment that was sent meanwhile, or is still being made, can be at the new type.
    func testANodeThatRefusesTheSelectedTypeTakesTheWalletBackAndKeepsTheType() async {
        failures = ["node primary taproot": Refused()]
        wallet.monitored = [.nativeSegwit, .taproot]
        let isDone = await settings.updateAddressType(.taproot) == .done
        XCTAssertFalse(isDone)
        XCTAssertEqual(settings.selectedAddressType, .nativeSegwit)
        XCTAssertEqual(saved, "nativeSegwit+taproot")
        XCTAssertEqual(steps.map { $0.components(separatedBy: ",")[0] }, [
            "wallet primary taproot", "node primary taproot", "wallet primary nativeSegwit", "look",
        ])
    }

    func testTheNewTypeStaysInTheListWhenTheWalletCannotGoBack() async {
        wallet.monitored = [.nativeSegwit]
        for failing in ["node primary taproot", "wallet primary taproot"] {
            settings.addressTypesToMonitor = [.nativeSegwit]
            failures = [failing: Refused(), "wallet primary nativeSegwit": Refused()]
            let change = await settings.updateAddressType(.taproot)
            XCTAssertEqual(change, .failed, failing)
            XCTAssertEqual(settings.selectedAddressType, .nativeSegwit, failing)
            XCTAssertEqual(saved, "nativeSegwit+taproot", failing)
        }
    }

    /// It may have switched before it closed.
    func testTheNewTypeStaysInTheListWhenTheWalletClosedDuringTheChange() async {
        wallet.monitored = [.nativeSegwit]
        for failing in ["node primary taproot", "wallet primary taproot"] {
            settings.addressTypesToMonitor = [.nativeSegwit]
            wallet.monitoredError = nil
            let closes: @MainActor (String) throws -> Void = { [weak self] in
                guard $0 == failing else { return }
                self?.wallet.monitoredError = OnchainWalletNotOpen()
                self?.failures = ["wallet primary nativeSegwit": OnchainWalletNotOpen()]
                throw failing.hasPrefix("node") ? Refused() : OnchainWalletNotOpen()
            }
            failures = [:]
            wallet.onTypeChange = { [weak self] in
                try closes("wallet \($0)")
                try self?.step("wallet \($0)")
            }
            node.onTypeChange = { try closes("node \($0)") }
            let change = await settings.updateAddressType(.taproot)
            XCTAssertEqual(change, .failed, failing)
            XCTAssertEqual(settings.selectedAddressType, .nativeSegwit, failing)
            XCTAssertEqual(saved, "nativeSegwit+taproot", failing)
        }
    }

    func testTheNewTypeLeavesTheListOnlyWhenTheWalletDoesNotHaveIt() async {
        failures = ["wallet primary taproot": Refused()]
        let cases: [(has: [Bitkit.AddressType]?, saved: String)] = [
            ([.nativeSegwit], "nativeSegwit"), ([.nativeSegwit, .taproot], "nativeSegwit+taproot"), (nil, "nativeSegwit+taproot"),
        ]
        for (has, expected) in cases {
            settings.addressTypesToMonitor = [.nativeSegwit]
            wallet.monitored = has
            let change = await settings.updateAddressType(.taproot)
            XCTAssertEqual(change, .failed)
            XCTAssertEqual(saved, expected, "The wallet has \(String(describing: has))")
        }
    }

    /// The app can end while the node is asked, and the next open reads the setting.
    func testTheOldTypeIsInTheListBeforeTheNodeIsAsked() async {
        settings.selectedAddressType = .taproot
        let change = await settings.updateAddressType(.legacy)
        XCTAssertEqual(change, .done)
        XCTAssertEqual(steps.first { $0.hasPrefix("node") }, "node primary legacy, nativeSegwit+taproot+legacy")
    }

    /// The server can take as long as it wants to answer, and the change is made by then. The receive address is of the type
    /// that is selected in the end, also when the second change fails.
    func testTheSelectedTypeCanChangeAgainWhileTheSyncOfAChangeHangs() async {
        settings.addressTypeWork.newAddress = { type, _ in type == .legacy ? "mlegacy" : type == .taproot ? "bcrt1ptaproot" : "bcrt1qnative" }
        for fails in [false, true] {
            settings.selectedAddressType = .nativeSegwit
            settings.addressTypesToMonitor = [.nativeSegwit]
            UserDefaults.standard.set("bcrt1qfirst", forKey: "onchainAddress")
            failures = fails ? ["wallet primary legacy": Refused()] : [:]
            wallet.monitored = [.nativeSegwit, .taproot]
            var syncs = 0
            var next: AddressTypeChange?
            wallet.onSync = { [weak self] in
                syncs += 1
                guard syncs == 1, let settings = self?.settings else { return }
                XCTAssertFalse(settings.isChangingAddressType)
                next = await settings.updateAddressType(.legacy)
                XCTAssertEqual(UserDefaults.standard.string(forKey: "onchainAddress"), fails ? "bcrt1ptaproot" : "mlegacy")
            }
            let change = await settings.updateAddressType(.taproot)
            XCTAssertEqual(change, .done)
            XCTAssertEqual(next, fails ? .failed : .done)
            XCTAssertEqual(settings.selectedAddressType, fails ? .taproot : .legacy)
            XCTAssertEqual(UserDefaults.standard.string(forKey: "onchainAddress"), fails ? "bcrt1ptaproot" : "mlegacy")
            XCTAssertFalse(settings.isChangingAddressType)
        }
    }

    /// The first change asks for an address of the second type, which owes its look then.
    func testAChangeAsksAgainForTheAddressThatAnEarlierOneWasRefused() async throws {
        settings.selectedAddressType = .nativeSegwit
        settings.addressTypesToMonitor = [.nativeSegwit]
        var asked: [AddressScriptType] = []
        settings.addressTypeWork.newAddress = { type, _ in
            asked.append(type)
            guard asked.count > 1 else { throw OnchainWalletScanOwed(refusesSends: false) }
            return "mlegacy"
        }
        let hold = Hold()
        var syncs = 0
        var second: Task<AddressTypeChange, Never>?
        wallet.onSync = { [weak self] in
            syncs += 1
            guard syncs == 1, let settings = self?.settings else { return await hold.wait() }
            second = Task { await settings.updateAddressType(.legacy) }
            await hold.waitUntilReached()
        }
        let first = await settings.updateAddressType(.taproot)
        XCTAssertEqual(first, .done)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "onchainAddress"), "")

        hold.release()
        let change = try await XCTUnwrap(second).value
        XCTAssertEqual(change, .done)
        XCTAssertEqual(asked, [.legacy, .legacy])
        XCTAssertEqual(UserDefaults.standard.string(forKey: "onchainAddress"), "mlegacy")
    }

    /// The wipe began, ended and another wallet is set up, all while the last step before the change stores something ran.
    private func replaceWallet(_ isSame: OpenFlag) {
        isSame.value = false
        settings.isChangingAddressType = false
        UserDefaults.standard.set("next-address", forKey: "onchainAddress")
        UserDefaults.standard.set("bitcoin:next-address", forKey: "bip21")
        settings.selectedAddressType = .nativeSegwit
        settings.addressTypesToMonitor = [.nativeSegwit]
    }

    private func assertNextWalletIsUntouched(_ message: String, line: UInt = #line) {
        XCTAssertEqual(UserDefaults.standard.string(forKey: "onchainAddress"), "next-address", message, line: line)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "bip21"), "bitcoin:next-address", message, line: line)
        XCTAssertEqual(settings.selectedAddressType, .nativeSegwit, message, line: line)
        XCTAssertEqual(saved, "nativeSegwit", message, line: line)
    }

    func testAnAddressTakenBeforeAWipeIsNotStoredForTheNextWallet() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        for (answer, message) in [("bcrt1ptaken", "an address"), (nil, "a failure")] as [(String?, String)] {
            isSame.value = true
            UserDefaults.standard.set("bcrt1qfirst", forKey: "onchainAddress")
            settings.addressTypeWork.newAddress = { [weak self] _, _ in
                self?.replaceWallet(isSame)
                guard let answer else { throw Refused() }
                return answer
            }
            let change = await settings.updateAddressType(.taproot)
            XCTAssertEqual(change, .stopped, message)
            assertNextWalletIsUntouched(message)
        }

        // Without a wipe the same address is stored
        isSame.value = true
        settings.addressTypeWork.newAddress = { _, _ in "bcrt1ptaken" }
        let isDone = await settings.updateAddressType(.taproot) == .done
        XCTAssertTrue(isDone)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "onchainAddress"), "bcrt1ptaken")
    }

    func testAChangeThatFailsAfterAWipePutsNoOldAddressBack() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        UserDefaults.standard.set("bcrt1qfirst", forKey: "onchainAddress")
        UserDefaults.standard.set("bitcoin:bcrt1qfirst", forKey: "bip21")
        wallet.onTypeChange = { [weak self] _ in
            self?.replaceWallet(isSame)
            throw Refused()
        }
        let change = await settings.updateAddressType(.taproot)
        XCTAssertEqual(change, .stopped)
        assertNextWalletIsUntouched("a refused change")
    }

    func testAChangeThatEndsAfterAWipeStoresNoType() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        wallet.onTypeChange = { [weak self] _ in self?.replaceWallet(isSame) }
        let change = await settings.updateAddressType(.taproot)
        XCTAssertEqual(change, .stopped)
        assertNextWalletIsUntouched("a change that worked")
        XCTAssertEqual(steps, [], "The node of the next wallet was asked")
    }

    /// The next wallet monitors `types`, and none of the work below may change them.
    private func replaceWallet(_ isSame: OpenFlag, types: [Bitkit.AddressType]) {
        isSame.value = false
        settings.isChangingAddressType = false
        settings.addressTypesToMonitor = types
    }

    func testALateAddWritesNothingAfterAWipe() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        for (wiping, fails) in [("wallet", false), ("node", false), ("node", true)] {
            let message = "wiped while the \(wiping) adds, fails: \(fails)"
            isSame.value = true
            steps = []
            settings.addressTypesToMonitor = [.nativeSegwit]
            let backend = wiping == "wallet" ? wallet : node
            wallet.onTypeChange = { [weak self] in try self?.step("wallet \($0)") }
            node.onTypeChange = { [weak self] in try self?.step("node \($0)") }
            backend.onTypeChange = { [weak self] in
                try self?.step("\(wiping) \($0)")
                self?.replaceWallet(isSame, types: [.nativeSegwit, .legacy])
                if fails {
                    throw Refused()
                }
            }
            let change = await settings.setMonitoring(.taproot, enabled: true)
            XCTAssertEqual(change, .stopped, message)
            XCTAssertEqual(saved, "nativeSegwit+legacy", message)
            XCTAssertNil(settings.lastAddressTypeError, message)
            XCTAssertEqual(steps.count, wiping == "wallet" ? 1 : 2, "\(message): \(steps)")
        }
    }

    func testALateRemoveWritesNothingAfterAWipe() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        for (wiping, fails) in [("balance", false), ("node", false), ("node", true)] {
            let message = "wiped during the \(wiping), fails: \(fails)"
            isSame.value = true
            steps = []
            settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            wallet.onBalance = { [weak self] in
                if wiping == "balance" {
                    self?.replaceWallet(isSame, types: [.nativeSegwit, .taproot, .legacy])
                }
            }
            node.onTypeChange = { [weak self] in
                try self?.step("node \($0)")
                self?.replaceWallet(isSame, types: [.nativeSegwit, .taproot, .legacy])
                if fails {
                    throw Refused()
                }
            }
            let change = await settings.setMonitoring(.taproot, enabled: false)
            XCTAssertEqual(change, .stopped, message)
            XCTAssertEqual(saved, "nativeSegwit+taproot+legacy", message)
            XCTAssertNil(settings.lastAddressTypeError, message)
            XCTAssertEqual(steps.count, wiping == "balance" ? 0 : 1, "\(message): \(steps)")
        }
    }

    func testAChangeThatWaitsForTheNodeAsksNoNodeOfTheNextWallet() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        var asked = 0
        settings.addressTypeWork.isNodeStarting = { [weak self] in
            asked += 1
            if asked == 2 {
                self?.replaceWallet(isSame, types: [.nativeSegwit, .taproot])
            }
            return asked == 2
        }
        let change = await settings.setMonitoring(.taproot, enabled: false)
        XCTAssertEqual(change, .stopped)
        XCTAssertEqual(steps, [])
        XCTAssertEqual(saved, "nativeSegwit+taproot")
    }

    func testTheCleanupOfARestoreTakesNoTypeFromTheNextWallet() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        for (wiping, fails) in [("balance", false), ("node", false), ("node", true)] {
            let message = "wiped during the \(wiping), fails: \(fails)"
            isSame.value = true
            steps = []
            settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            let next: [Bitkit.AddressType] = wiping == "balance" ? [.nativeSegwit, .taproot] : [.nativeSegwit]
            wallet.onBalance = { [weak self] in
                if wiping == "balance" {
                    self?.replaceWallet(isSame, types: next)
                }
            }
            node.onTypeChange = { [weak self] in
                try self?.step("node \($0)")
                self?.replaceWallet(isSame, types: next)
                if fails {
                    throw Refused()
                }
            }
            let isDone = await settings.pruneEmptyAddressTypesAfterRestore()
            XCTAssertFalse(isDone, message)
            XCTAssertEqual(settings.addressTypesToMonitor, next, message)
            XCTAssertEqual(steps.count, wiping == "balance" ? 0 : 1, "\(message): \(steps)")
        }
    }

    func testAWipeWhileTheNodeFollowsLeavesTheNextWalletItsSelectedType() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        for fails in [false, true] {
            isSame.value = true
            steps = []
            settings.selectedAddressType = .nativeSegwit
            settings.addressTypesToMonitor = [.nativeSegwit]
            node.onTypeChange = { [weak self] in
                try self?.step("node \($0)")
                self?.replaceWallet(isSame)
                if fails {
                    throw Refused()
                }
            }
            let change = await settings.updateAddressType(.taproot)
            XCTAssertEqual(change, .stopped)
            assertNextWalletIsUntouched("the node fails: \(fails)")
            XCTAssertEqual(steps.count, 2, "Only the wallet and the node of before were asked: \(steps)")
        }
    }

    func testWhatAWipedWalletMonitoredIsNotTakenOver() async {
        wallet.monitored = [.taproot]
        settings.addressTypesToMonitor = [.nativeSegwit, .legacy]
        await settings.syncMonitoredTypesFromWallet { false }
        XCTAssertEqual(saved, "nativeSegwit+legacy")
    }

    func testAWipeWhileARefusedTypeIsTakenBackRemovesNoTypeFromTheNextWallet() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        failures = ["node primary taproot": Refused()]
        wallet.onTypeChange = { [weak self] in
            try self?.step("wallet \($0)")
            if $0 == "primary nativeSegwit" {
                self?.replaceWallet(isSame)
            }
        }
        let change = await settings.updateAddressType(.taproot)
        XCTAssertEqual(change, .stopped)
        XCTAssertEqual(steps.map { $0.components(separatedBy: ",")[0] }, [
            "wallet primary taproot", "node primary taproot", "wallet primary nativeSegwit",
        ])
        assertNextWalletIsUntouched("a type taken back")
    }

    func testAStoppedChangeDoesNotEndTheChangeOfTheNextWallet() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        wallet.onTypeChange = { [weak self] _ in
            self?.replaceWallet(isSame)
            self?.settings.isChangingAddressType = true
        }
        let changes: [@MainActor () async -> AddressTypeChange] = [
            { await self.settings.updateAddressType(.taproot) }, { await self.settings.setMonitoring(.taproot, enabled: true) },
        ]
        for change in changes {
            isSame.value = true
            settings.isChangingAddressType = false
            let outcome = await change()
            XCTAssertEqual(outcome, .stopped)
            XCTAssertTrue(settings.isChangingAddressType, "The next wallet's change still runs")
        }
        // The wipe itself ends the change of its own wallet
        settings.resetToDefaults()
        XCTAssertFalse(settings.isChangingAddressType)
    }

    /// The wallet and the node did all by then, so only the last look can tell.
    func testAWipeDuringTheLastStepIsNoSuccess() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        for step in ["sync", "remove"] {
            isSame.value = true
            settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            var syncs = 0
            wallet.onSync = { [weak self] in
                syncs += 1
                if step == "sync", syncs == 3 {
                    self?.replaceWallet(isSame)
                }
            }
            wallet.onTypeChange = {
                [weak self] _ in if step == "remove" {
                    self?.replaceWallet(isSame)
                }
            }
            let isDone = await settings.pruneEmptyAddressTypesAfterRestore()
            XCTAssertFalse(isDone, "The mark of the next wallet would be cleared: \(step)")
        }

        isSame.value = true
        wallet.onTypeChange = nil
        wallet.onSync = { [weak self] in self?.replaceWallet(isSame) }
        let change = await settings.setMonitoring(.taproot, enabled: true)
        XCTAssertEqual(change, .stopped)
    }

    func testAWipeDuringARefreshOfTheSharedAddressesStopsTheChange() async {
        let isSame = OpenFlag()
        settings.addressTypeWork.sameWallet = { { isSame.value } }
        for (wiped, asked) in [("sync", []), ("contacts", ["contacts"]), ("public", ["contacts", "public"]), ("none", ["contacts", "public"])] {
            isSame.value = true
            settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
            var refreshed: [String] = []
            let refresh: @MainActor (String) -> Void = { [weak self] in
                if $0 != "sync" {
                    refreshed.append($0)
                }
                if $0 == wiped {
                    self?.replaceWallet(isSame)
                }
            }
            wallet.onSync = { refresh("sync") }
            settings.addressTypeWork.refreshContacts = { _ in refresh("contacts") }
            settings.addressTypeWork.refreshPublicAddress = { _ in refresh("public") }
            let change = await settings.setMonitoring(.taproot, enabled: false, wallet: WalletViewModel())
            XCTAssertEqual(change, wiped == "none" ? .done : .stopped, wiped)
            XCTAssertEqual(refreshed, asked, wiped)
        }
    }

    func testOnlyARefusalWithoutAnErrorSaysThatATypeHasABalance() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        let general = t("settings__adv__addr_type_monitored_failed_desc")
        let balance = t("settings__adv__addr_type_cannot_disable_balance_desc", variables: ["type": Bitkit.AddressType.taproot.localizedTitle])
        XCTAssertNotEqual(general, balance)

        failures = ["node remove taproot": Refused()]
        var change = await settings.setMonitoring(.taproot, enabled: false)
        XCTAssertEqual(change, .failed)
        XCTAssertEqual(settings.monitoringFailure(.taproot, enabled: false).description, general)

        failures = [:]
        wallet.typeBalances[.taproot] = 1
        change = await settings.setMonitoring(.taproot, enabled: false)
        XCTAssertEqual(change, .failed)
        XCTAssertEqual(settings.monitoringFailure(.taproot, enabled: false).description, balance)
    }

    func testASecondTapDuringAChangeDoesNotSayThatATypeHasABalance() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot, .legacy]
        wallet.typeBalances[.taproot] = 1
        var second: AddressTypeChange?
        var told: String?
        settings.addressTypeWork.isHistoryComplete = { @MainActor [settings] in
            second = await settings.setMonitoring(.legacy, enabled: false)
            told = settings.monitoringFailure(.legacy, enabled: false).description
            return true
        }
        let first = await settings.setMonitoring(.taproot, enabled: false)

        XCTAssertEqual(second, .failed)
        XCTAssertEqual(told, t("settings__adv__addr_type_monitored_failed_desc"))
        // The first one still tells its own reason
        XCTAssertEqual(first, .failed)
        XCTAssertEqual(
            settings.monitoringFailure(.taproot, enabled: false).description,
            t("settings__adv__addr_type_cannot_disable_balance_desc", variables: ["type": Bitkit.AddressType.taproot.localizedTitle])
        )
        XCTAssertEqual(steps, [])
    }

    func testNoChangeBeginsWhileAWipeRuns() async {
        settings.addressTypeWork.sameWallet = { { false } }
        let changes = await [settings.updateAddressType(.taproot), settings.setMonitoring(.taproot, enabled: true)]
        XCTAssertEqual(changes, [.stopped, .stopped])
        XCTAssertEqual(steps, [])
        XCTAssertFalse(settings.isChangingAddressType)
    }

    func testTheSettingStaysWhenTheWalletCannotSayWhatItMonitors() async {
        settings.addressTypesToMonitor = [.nativeSegwit, .legacy]
        wallet.monitored = nil
        await settings.syncMonitoredTypesFromWallet()
        XCTAssertEqual(saved, "nativeSegwit+legacy")
        wallet.monitored = [.taproot]
        await settings.syncMonitoredTypesFromWallet()
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot, .legacy], "None leaves the setting")
    }
}
