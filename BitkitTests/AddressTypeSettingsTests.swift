@testable import Bitkit
import enum BitkitCore.OnchainWalletError
import Combine
import LDKNode
import XCTest

/// Tests for the multi-address-type feature in SettingsViewModel.
/// Covers address type conversion, monitoring, native witness rules, and backup/restore.
@MainActor
final class AddressTypeSettingsTests: XCTestCase {
    private let settings = SettingsViewModel.shared

    override func setUp() {
        super.setUp()
        // `resetToDefaults()` writes ~30 real keys, including pinEnabled, useBiometrics and
        // requirePinForPayments; the tests then write address-type keys directly.
        snapshotAppDefaultsDomain()
        settings.resetToDefaults()
        settings.addressTypeWork = OnchainAddressTypeWork(
            wallet: { ObservingBackend() }, node: ObservingBackend(), hasNode: { false }, isDoneWithChannels: { true },
            isHistoryComplete: { true }, spentTypes: { _ in OnchainSpentTypes() }, accountAdded: {}
        )
        addTeardownBlock { @MainActor in SettingsViewModel.shared.addressTypeWork = OnchainAddressTypeWork() }
    }

    // MARK: - SettingsBackupConfig (address type keys)

    func testSettingsBackupConfigContainsAddressTypeKeys() {
        XCTAssertTrue(SettingsBackupConfig.settingsKeyTypes.keys.contains("selectedAddressType"))
        XCTAssertTrue(SettingsBackupConfig.settingsKeyTypes.keys.contains("addressTypesToMonitor"))
        XCTAssertTrue(SettingsBackupConfig.settingsKeys.contains("selectedAddressType"))
        XCTAssertTrue(SettingsBackupConfig.settingsKeys.contains("addressTypesToMonitor"))
    }

    // MARK: - AddressType stringValue (storage string)

    func testAddressTypeStringValue() {
        XCTAssertEqual(Bitkit.AddressType.legacy.stringValue, "legacy")
        XCTAssertEqual(Bitkit.AddressType.nestedSegwit.stringValue, "nestedSegwit")
        XCTAssertEqual(Bitkit.AddressType.nativeSegwit.stringValue, "nativeSegwit")
        XCTAssertEqual(Bitkit.AddressType.taproot.stringValue, "taproot")
    }

    // MARK: - AddressType from(string:)

    func testAddressTypeFromString() {
        XCTAssertEqual(Bitkit.AddressType.from(string: "legacy"), .legacy)
        XCTAssertEqual(Bitkit.AddressType.from(string: "nestedSegwit"), .nestedSegwit)
        XCTAssertEqual(Bitkit.AddressType.from(string: "nativeSegwit"), .nativeSegwit)
        XCTAssertEqual(Bitkit.AddressType.from(string: "taproot"), .taproot)
    }

    func testAddressTypeFromStringInvalidReturnsNil() {
        XCTAssertNil(Bitkit.AddressType.from(string: "invalid"))
        XCTAssertNil(Bitkit.AddressType.from(string: ""))
        XCTAssertNil(Bitkit.AddressType.from(string: "p2wpkh"))
    }

    // MARK: - addressTypesToMonitor round-trip

    func testAddressTypesToMonitorHandlesWhitespace() {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        // Simulate comma-separated string with spaces (as could come from restore/migration)
        UserDefaults.standard.set("nativeSegwit , taproot", forKey: "addressTypesToMonitor")
        UserDefaults.standard.synchronize()
        let monitored = settings.addressTypesToMonitor
        XCTAssertTrue(monitored.contains(.nativeSegwit))
        XCTAssertTrue(monitored.contains(.taproot))
    }

    func testSelectedAddressTypeReturnsDefaultForInvalidStoredValue() {
        UserDefaults.standard.set("invalidType", forKey: "selectedAddressType")
        UserDefaults.standard.synchronize()
        XCTAssertEqual(settings.selectedAddressType, .nativeSegwit)
    }

    func testAddressTypesToMonitorRoundTrip() {
        let types: [Bitkit.AddressType] = [.nativeSegwit, .taproot]
        settings.addressTypesToMonitor = types
        XCTAssertEqual(settings.addressTypesToMonitor, types)

        let allTypes: [Bitkit.AddressType] = [.legacy, .nestedSegwit, .nativeSegwit, .taproot]
        settings.addressTypesToMonitor = allTypes
        XCTAssertEqual(settings.addressTypesToMonitor, allTypes)
    }

    // MARK: - isMonitoring

    func testIsMonitoring() {
        settings.addressTypesToMonitor = [.nativeSegwit]
        XCTAssertTrue(settings.isMonitoring(.nativeSegwit))
        XCTAssertFalse(settings.isMonitoring(.taproot))
        XCTAssertFalse(settings.isMonitoring(.legacy))

        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        XCTAssertTrue(settings.isMonitoring(.nativeSegwit))
        XCTAssertTrue(settings.isMonitoring(.taproot))
        XCTAssertFalse(settings.isMonitoring(.legacy))
    }

    // MARK: - ensureMonitoring

    func testEnsureMonitoringAddsType() {
        settings.addressTypesToMonitor = [.nativeSegwit]
        settings.ensureMonitoring(.taproot)
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot))
        XCTAssertEqual(settings.addressTypesToMonitor.count, 2)
    }

    func testEnsureMonitoringNoOpWhenAlreadyPresent() {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        settings.ensureMonitoring(.taproot)
        XCTAssertEqual(settings.addressTypesToMonitor.count, 2)
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot))
    }

    // MARK: - A change that was made already

    func testATypeThatIsAlreadyAsAskedForIsNoFailureInEitherWallet() {
        let added: [Error] = [
            NodeError.AddressTypeAlreadyMonitored(message: ""), OnchainWalletError.AddressTypeAlreadyMonitored,
            Bitkit.AppError(error: OnchainWalletError.AddressTypeAlreadyMonitored),
        ]
        let removed: [Error] = [
            NodeError.AddressTypeNotMonitored(message: ""), OnchainWalletError.AddressTypeNotMonitored,
            Bitkit.AppError(error: OnchainWalletError.AddressTypeNotMonitored),
        ]
        for error in added {
            XCTAssertTrue(SettingsViewModel.isAlreadyInDesiredState(error, enabled: true), "\(error)")
            XCTAssertFalse(SettingsViewModel.isAlreadyInDesiredState(error, enabled: false), "\(error)")
        }
        for error in removed {
            XCTAssertFalse(SettingsViewModel.isAlreadyInDesiredState(error, enabled: true), "\(error)")
            XCTAssertTrue(SettingsViewModel.isAlreadyInDesiredState(error, enabled: false), "\(error)")
        }
        XCTAssertFalse(SettingsViewModel.isAlreadyInDesiredState(OnchainWalletError.AddressTypeIsPrimary, enabled: false))
    }

    // MARK: - Prune after a restore

    func testAPruneKeepsATypeWhoseBalanceItCannotReadAndSaysThatItIsNotDone() async {
        let wallet = ObservingBackend()
        settings.addressTypesToMonitor = [.legacy, .nestedSegwit, .nativeSegwit, .taproot]
        wallet.typeBalances = [.legacy: 0, .taproot: 500]
        let isDone = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
        XCTAssertFalse(isDone)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nestedSegwit, .nativeSegwit, .taproot])
        XCTAssertEqual(wallet.removedTypes, [.legacy])

        wallet.typeBalances[.nestedSegwit] = 0
        let isDoneNow = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
        XCTAssertTrue(isDoneNow)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot])
        let isStillDone = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
        XCTAssertTrue(isStillDone, "nothing to change")
    }

    func testAPruneAsksTheWalletAgainWhetherItFoundEverything() async {
        let wallet = ObservingBackend()
        settings.addressTypesToMonitor = [.legacy, .nativeSegwit]
        wallet.typeBalances = [.legacy: 0]
        for answer in [{ false }, { throw OnchainWalletNotOpen() }] as [() async throws -> Bool] {
            settings.addressTypeWork.isHistoryComplete = answer
            let isDone = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
            XCTAssertFalse(isDone)
            XCTAssertEqual(wallet.removedTypes, [])
            XCTAssertEqual(Set(settings.addressTypesToMonitor), [.legacy, .nativeSegwit])
        }
    }

    func testAPruneKeepsATypeThatGotMoneyWhileTheNodeLetGoOfIt() async {
        let wallet = ObservingBackend(), node = ObservingBackend()
        settings.addressTypeWork.node = node
        settings.addressTypeWork.hasNode = { true }
        for balance in [1, nil] as [UInt64?] {
            settings.addressTypesToMonitor = [.legacy, .nativeSegwit]
            wallet.typeBalances = [.legacy: 0]
            node.onTypeChange = { _ in wallet.typeBalances[.legacy] = balance }
            let isDone = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
            XCTAssertEqual(isDone, balance != nil, "One it cannot read is looked at again")
            XCTAssertEqual(Set(settings.addressTypesToMonitor), [.legacy, .nativeSegwit])
            XCTAssertEqual(wallet.removedTypes, [])
        }
    }

    func testAPruneKeepsATypeTheNodeKeeps() async {
        let wallet = ObservingBackend(), node = ObservingBackend()
        settings.addressTypeWork.node = node
        settings.addressTypeWork.hasNode = { true }
        settings.addressTypesToMonitor = [.legacy, .nativeSegwit, .taproot]
        wallet.typeBalances = [.legacy: 0, .taproot: 0]
        node.onTypeChange = {
            if $0 == "remove legacy" {
                throw OnchainSendAttemptError.unresolved
            }
        }
        let isDone = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
        XCTAssertFalse(isDone)
        XCTAssertEqual(node.removedTypes, [.taproot])
        XCTAssertEqual(wallet.removedTypes, [.taproot], "The wallet must have every type the node pays closed channels to")
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.legacy, .nativeSegwit])
    }

    func testAPruneKeepsTheSelectedType() async {
        let wallet = ObservingBackend()
        settings.addressTypesToMonitor = [.legacy, .nativeSegwit, .taproot]
        settings.selectedAddressType = .taproot
        wallet.typeBalances = [.legacy: 0, .taproot: 0]
        let isDone = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
        XCTAssertTrue(isDone)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot])
        XCTAssertEqual(wallet.removedTypes, [.legacy])
    }

    func testAPruneLeavesWhatTheUserChangedWhileItReadTheBalances() async {
        let wallet = ObservingBackend()
        let settings = settings
        settings.addressTypesToMonitor = [.legacy, .nativeSegwit, .taproot]
        wallet.typeBalances = [.legacy: 0, .taproot: 0]
        wallet.onBalance = {
            settings.ensureMonitoring(.nestedSegwit)
            settings.selectedAddressType = .taproot
        }
        _ = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nestedSegwit, .nativeSegwit, .taproot])
        XCTAssertEqual(wallet.removedTypes, [.legacy])
    }

    func testAPruneStepsBackFromAChangeThatIsUnderWay() async {
        let wallet = ObservingBackend()
        let settings = settings
        settings.addressTypesToMonitor = [.legacy, .nativeSegwit]
        wallet.typeBalances = [.legacy: 0]
        wallet.onBalance = { settings.isChangingAddressType = true }
        defer { settings.isChangingAddressType = false }
        let isDone = await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
        XCTAssertFalse(isDone)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.legacy, .nativeSegwit])
        XCTAssertEqual(wallet.removedTypes, [])
    }

    func testAPruneThatAWipeCancelledChangesNothing() async {
        let wallet = ObservingBackend()
        settings.addressTypesToMonitor = [.legacy, .nativeSegwit]
        wallet.typeBalances = [.legacy: 0]
        let settings = settings
        let prune = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await settings.pruneEmptyAddressTypesAfterRestore(using: wallet)
        }
        let isDone = await prune.value
        XCTAssertFalse(isDone)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.legacy, .nativeSegwit])
        XCTAssertEqual(wallet.removedTypes, [])
    }

    // MARK: - Required refund address type

    func testNativeSegwitIsAlwaysRequiredForRefundMonitoring() {
        settings.addressTypesToMonitor = [.nativeSegwit]
        XCTAssertTrue(settings.isRequiredRefundAddressType(.nativeSegwit))
    }

    func testTaprootDoesNotReplaceNativeSegwitRefundMonitoring() {
        settings.addressTypesToMonitor = [.taproot]
        XCTAssertFalse(settings.isRequiredRefundAddressType(.taproot))
    }

    func testLegacyIsNotRequiredForRefundMonitoring() {
        settings.addressTypesToMonitor = [.legacy]
        XCTAssertFalse(settings.isRequiredRefundAddressType(.legacy))
    }

    func testNestedSegwitIsNotRequiredForRefundMonitoring() {
        settings.addressTypesToMonitor = [.nestedSegwit]
        XCTAssertFalse(settings.isRequiredRefundAddressType(.nestedSegwit))
    }

    func testNativeSegwitRemainsRequiredWhenTaprootIsMonitored() {
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        XCTAssertTrue(settings.isRequiredRefundAddressType(.nativeSegwit))
        XCTAssertFalse(settings.isRequiredRefundAddressType(.taproot))
    }

    func testStartupStateNormalizesTaprootOnlyMonitoring() throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("taproot", forKey: "selectedAddressType")
        defaults.set("taproot", forKey: "addressTypesToMonitor")

        let state = LightningService.addressTypeStateFromUserDefaults(defaults)

        XCTAssertEqual(state.selectedType, .taproot)
        XCTAssertEqual(state.monitoredTypes, [.taproot, .nativeSegwit])
        XCTAssertEqual(defaults.string(forKey: "addressTypesToMonitor"), "taproot,nativeSegwit")
    }

    // MARK: - resetToDefaults

    func testResetToDefaultsSetsAddressTypes() {
        settings.addressTypesToMonitor = [.legacy, .taproot]
        settings.selectedAddressType = .taproot

        settings.resetToDefaults()

        XCTAssertEqual(settings.selectedAddressType, .nativeSegwit)
        XCTAssertEqual(settings.addressTypesToMonitor, [.nativeSegwit])
    }

    func testResetToDefaultsReloadsServerStateAfterPreferencesAreCleared() {
        let oldServer = ElectrumServer(host: "old.example.com", port: 50001, protocolType: .tcp)
        settings.electrumConfigService.saveServerConfig(oldServer)
        settings.electrumCurrentServer = oldServer
        settings.electrumHost = "unsaved.example.com"
        settings.electrumPort = "50002"
        settings.electrumSelectedProtocol = .ssl
        settings.electrumIsConnected = true
        settings.electrumIsLoading = true

        settings.rgsConfigService.saveServerUrl("https://old.example.com")

        UserDefaults.standard.removeObject(forKey: "electrumServer")
        UserDefaults.standard.removeObject(forKey: "rapidGossipSyncUrl")
        settings.resetToDefaults()

        let defaultServer = settings.electrumConfigService.getDefaultServer()
        XCTAssertNil(settings.electrumConfigService.getStoredServer())
        XCTAssertEqual(settings.electrumCurrentServer, defaultServer)
        XCTAssertEqual(settings.electrumHost, defaultServer.host)
        XCTAssertEqual(settings.electrumPort, defaultServer.portString)
        XCTAssertEqual(settings.electrumSelectedProtocol, defaultServer.protocolType)
        XCTAssertFalse(settings.electrumIsConnected)
        XCTAssertFalse(settings.electrumIsLoading)

        XCTAssertEqual(settings.rgsConfigService.getCurrentServerUrl(), settings.rgsConfigService.getDefaultServerUrl())
    }

    // MARK: - Backup/Restore

    func testGetSettingsDictionaryIncludesAddressTypes() {
        settings.selectedAddressType = .taproot
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]
        UserDefaults.standard.synchronize()

        let dict = settings.getSettingsDictionary()

        XCTAssertEqual(dict["selectedAddressType"] as? String, "taproot")
        XCTAssertEqual(dict["addressTypesToMonitor"] as? String, "nativeSegwit,taproot")
    }

    func testRestoreSettingsDictionaryAddressTypes() {
        let dict: [String: Any] = [
            "selectedAddressType": "taproot",
            "addressTypesToMonitor": "nativeSegwit,taproot",
        ]

        settings.restoreSettingsDictionary(dict)

        XCTAssertEqual(UserDefaults.standard.string(forKey: "selectedAddressType"), "taproot")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "addressTypesToMonitor"), "nativeSegwit,taproot")
    }

    func testRestoreSettingsDictionaryNormalizesTaprootOnlyMonitoring() {
        settings.restoreSettingsDictionary([
            "selectedAddressType": "taproot",
            "addressTypesToMonitor": "taproot",
        ])

        XCTAssertEqual(settings.selectedAddressType, .taproot)
        XCTAssertEqual(settings.addressTypesToMonitor, [.taproot, .nativeSegwit])
    }

    func testRestoreSettingsDictionaryFiltersInvalidAddressTypes() {
        // Restore writes raw string; parseAddressTypesString filters invalid when reading
        let dict: [String: Any] = [
            "addressTypesToMonitor": "nativeSegwit,invalid,taproot",
        ]
        settings.restoreSettingsDictionary(dict)

        let raw = UserDefaults.standard.string(forKey: "addressTypesToMonitor")
        XCTAssertEqual(raw, "nativeSegwit,invalid,taproot", "Restore should write raw string")
        let monitored = SettingsViewModel.parseAddressTypesString(raw ?? "")
        XCTAssertEqual(monitored, [.nativeSegwit, .taproot], "Invalid types should be filtered when parsing")
    }

    // MARK: - KVO / Publisher notification

    func testSettingsPublisherFiresOnAddressTypeChange() {
        let expectation = XCTestExpectation(description: "settingsPublisher should fire when selectedAddressType changes")
        var receivedDict: [String: Any]?

        settings.selectedAddressType = .nativeSegwit
        UserDefaults.standard.synchronize()

        let cancellable = settings.settingsPublisher
            .first()
            .sink { dict in
                receivedDict = dict
                expectation.fulfill()
            }

        settings.selectedAddressType = .taproot

        wait(for: [expectation], timeout: 2.0)

        XCTAssertEqual(receivedDict?["selectedAddressType"] as? String, "taproot",
                       "Publisher should contain updated selectedAddressType")
        cancellable.cancel()
    }

    func testSettingsPublisherFiresOnMonitoredTypesChange() {
        let expectation = XCTestExpectation(description: "settingsPublisher should fire when addressTypesToMonitor changes")
        var receivedDict: [String: Any]?

        settings.addressTypesToMonitor = [.nativeSegwit]
        UserDefaults.standard.synchronize()

        let cancellable = settings.settingsPublisher
            .first()
            .sink { dict in
                receivedDict = dict
                expectation.fulfill()
            }

        settings.addressTypesToMonitor = [.nativeSegwit, .taproot]

        wait(for: [expectation], timeout: 2.0)

        XCTAssertEqual(receivedDict?["addressTypesToMonitor"] as? String, "nativeSegwit,taproot",
                       "Publisher should contain updated addressTypesToMonitor")
        cancellable.cancel()
    }

    func testFullBackupRestoreRoundTrip() {
        settings.selectedAddressType = .taproot
        settings.addressTypesToMonitor = [.nativeSegwit, .taproot, .legacy]
        settings.hideBalance = true
        settings.storeQuickpaySettings(enabled: true, amount: 1, dailyLimitMultiplier: 10)
        UserDefaults.standard.synchronize()

        let backupDict = settings.getSettingsDictionary()

        settings.resetToDefaults()
        UserDefaults.standard.synchronize()

        XCTAssertEqual(settings.selectedAddressType, .nativeSegwit, "Should be default after reset")
        XCTAssertEqual(settings.addressTypesToMonitor, [.nativeSegwit], "Should be default after reset")

        settings.restoreSettingsDictionary(backupDict)
        UserDefaults.standard.synchronize()

        XCTAssertEqual(settings.selectedAddressType, .taproot,
                       "selectedAddressType should survive full backup→reset→restore cycle")
        XCTAssertEqual(settings.addressTypesToMonitor, [.nativeSegwit, .taproot, .legacy],
                       "addressTypesToMonitor should survive full backup→reset→restore cycle")
        XCTAssertEqual(settings.hideBalance, true,
                       "hideBalance should survive full backup→reset→restore cycle")
        XCTAssertEqual(settings.enableQuickpay, true,
                       "enableQuickpay should survive full backup→reset→restore cycle")
        XCTAssertEqual(settings.quickpayAmount, 1,
                       "quickpayAmount should survive full backup→reset→restore cycle")
        XCTAssertEqual(settings.quickpayDailyLimitMultiplier, 10,
                       "quickpayDailyLimitMultiplier should survive full backup→reset→restore cycle")
        XCTAssertEqual(backupDict["quickPayAmount"] as? Int, 1)
        XCTAssertEqual(backupDict["quickPayDailyLimitMultiplier"] as? Int, 10)
    }

    func testNearbyPaymentsFollowARestoredBackup() {
        settings.enableNearbyPayments = false
        var backupDict = settings.getSettingsDictionary()
        XCTAssertEqual(backupDict["isNearbyPaymentsEnabled"] as? Bool, false)

        settings.resetToDefaults()
        XCTAssertTrue(settings.enableNearbyPayments)

        settings.restoreSettingsDictionary(backupDict)
        XCTAssertFalse(settings.enableNearbyPayments, "A restored off must apply without a relaunch")

        backupDict.removeValue(forKey: "isNearbyPaymentsEnabled")
        settings.restoreSettingsDictionary(backupDict)
        XCTAssertTrue(settings.enableNearbyPayments, "A backup without the key restores the default on")
    }

    func testRestoresQuickpayAmountFromAndroidKey() {
        settings.restoreSettingsDictionary(["quickPayAmount": 1])

        XCTAssertEqual(settings.quickpayAmount, 1)
    }

    func testUsdtPreferenceSurvivesBackupAndMissingPreferenceRequiresConsent() {
        for preference in [UsdtPreference.enabled, .disabled, .undecided] {
            settings.usdtPreference = preference
            let backup = settings.getSettingsDictionary()
            XCTAssertEqual(backup[UsdtPreference.key] as? String, preference.rawValue)

            settings.resetToDefaults()
            settings.restoreSettingsDictionary(backup)
            XCTAssertEqual(settings.usdtPreference, preference)
        }

        settings.usdtPreference = .enabled
        settings.restoreSettingsDictionary([:])
        XCTAssertEqual(settings.usdtPreference, .undecided)
        XCTAssertFalse(UsdtPreference.isEnabled())
    }

    func testRestoresDailyLimitMultiplierFromAndroidKey() {
        settings.restoreSettingsDictionary(["quickPayDailyLimitMultiplier": 3])

        XCTAssertEqual(settings.quickpayDailyLimitMultiplier, 3)
    }

    func testInvalidDailyLimitMultiplierFallsBackToDefault() {
        settings.restoreSettingsDictionary(["quickPayDailyLimitMultiplier": 7])

        XCTAssertEqual(settings.quickpayDailyLimitMultiplier, 5)
    }
}
