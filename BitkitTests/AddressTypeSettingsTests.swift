@testable import Bitkit
import Combine
import LDKNode
import os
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
    }

    // MARK: - SettingsBackupConfig (address type keys)

    func testSettingsBackupConfigContainsAddressTypeKeys() {
        XCTAssertTrue(SettingsBackupConfig.settingsKeyTypes.keys.contains("selectedAddressType"))
        XCTAssertTrue(SettingsBackupConfig.settingsKeyTypes.keys.contains("addressTypesToMonitor"))
        XCTAssertTrue(SettingsBackupConfig.settingsKeys.contains("selectedAddressType"))
        XCTAssertTrue(SettingsBackupConfig.settingsKeys.contains("addressTypesToMonitor"))
    }

    // MARK: - LDKNode.AddressType stringValue (storage string)

    func testAddressTypeStringValue() {
        XCTAssertEqual(LDKNode.AddressType.legacy.stringValue, "legacy")
        XCTAssertEqual(LDKNode.AddressType.nestedSegwit.stringValue, "nestedSegwit")
        XCTAssertEqual(LDKNode.AddressType.nativeSegwit.stringValue, "nativeSegwit")
        XCTAssertEqual(LDKNode.AddressType.taproot.stringValue, "taproot")
    }

    // MARK: - LDKNode.AddressType from(string:)

    func testAddressTypeFromString() {
        XCTAssertEqual(LDKNode.AddressType.from(string: "legacy"), .legacy)
        XCTAssertEqual(LDKNode.AddressType.from(string: "nestedSegwit"), .nestedSegwit)
        XCTAssertEqual(LDKNode.AddressType.from(string: "nativeSegwit"), .nativeSegwit)
        XCTAssertEqual(LDKNode.AddressType.from(string: "taproot"), .taproot)
    }

    func testAddressTypeFromStringInvalidReturnsNil() {
        XCTAssertNil(LDKNode.AddressType.from(string: "invalid"))
        XCTAssertNil(LDKNode.AddressType.from(string: ""))
        XCTAssertNil(LDKNode.AddressType.from(string: "p2wpkh"))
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
        let types: [LDKNode.AddressType] = [.nativeSegwit, .taproot]
        settings.addressTypesToMonitor = types
        XCTAssertEqual(settings.addressTypesToMonitor, types)

        let allTypes: [LDKNode.AddressType] = [.legacy, .nestedSegwit, .nativeSegwit, .taproot]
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

    // MARK: - monitorAllAddressTypes

    func testMonitorAllAddressTypes() {
        settings.addressTypesToMonitor = [.nativeSegwit]
        settings.monitorAllAddressTypes()
        XCTAssertEqual(settings.addressTypesToMonitor.count, 4)
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.legacy))
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.nestedSegwit))
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.nativeSegwit))
        XCTAssertTrue(settings.addressTypesToMonitor.contains(.taproot))
    }

    // MARK: - Types with an address someone else holds

    func testARestoreWatchesATypeAContactHoldsAnAddressOfAndKeepsItWhileEmpty() async throws {
        let suite = "AddressTypeSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reservations = ReceiveAddressReservationStore(defaults: defaults)
        await reservations.restoreBackup(nil, givenAddresses: ["contact": [PaykitGivenAddress(addressType: "taproot", receiveIndex: 3)]])
        settings.addressTypesToMonitor = [.nativeSegwit]

        await settings.monitorReservedAddressTypes(reservations: reservations)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot])

        settings.monitorAllAddressTypes()
        await settings.pruneEmptyAddressTypesAfterRestore(reservations: reservations) { _ in 0 }
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot], "An empty type nobody holds an address of goes")
    }

    func testATypeAMergeAddsWhileARestoreLooksForEmptyTypesStaysOn() async throws {
        let before: [(name: String, types: [AddressScriptType])] = [
            ("off before", [.nativeSegwit, .nestedSegwit, .legacy]),
            ("already on, as after a restore", AddressScriptType.allAddressTypes),
        ]
        for (name, types) in before {
            let reservations = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(name), operations: .init(
                resolve: { _, index in "\(index)" }, reveal: { _, _, _ in }
            ))
            var additions = BackupMerge.WalletAdditions()
            additions.reservedReceiveIndexCeilings = ["taproot": 4]
            settings.addressTypesToMonitor = types

            await settings.pruneEmptyAddressTypesAfterRestore(reservations: reservations) { [additions] _ in
                try await BackupService.applyMergedWallet(additions, reservations: reservations, monitorOnNode: { _, _ in })
                return 0
            }

            XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot], name)
        }
    }

    func testATypeAMergeAddsWhileTheUserChangesAnotherStaysOn() async {
        struct Refused: Error {}
        settings.addressTypesToMonitor = [.nativeSegwit, .legacy]
        let isSwitchedOff = await settings.setMonitoring(.legacy, enabled: false, balance: { [settings] _ in
            settings.ensureMonitoring([.taproot])
            return 0
        }, changeOnNode: {})
        XCTAssertTrue(isSwitchedOff)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot], "switched off")

        settings.addressTypesToMonitor = [.nativeSegwit, .legacy]
        let isStillOn = await settings.setMonitoring(.legacy, enabled: false, balance: { _ in 0 }, changeOnNode: { [settings] in
            settings.ensureMonitoring([.taproot])
            throw Refused()
        })
        XCTAssertFalse(isStillOn)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .legacy, .taproot], "not switched off")

        settings.addressTypesToMonitor = [.nativeSegwit]
        let isSwitchedOn = await settings.setMonitoring(.legacy, enabled: true, changeOnNode: { [settings] in
            settings.ensureMonitoring([.taproot])
            throw Refused()
        })
        XCTAssertFalse(isSwitchedOn)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot], "not switched on")

        // Also when it is the very type the node then refuses.
        settings.addressTypesToMonitor = [.nativeSegwit]
        _ = await settings.setMonitoring(.taproot, enabled: true, changeOnNode: { [settings] in
            settings.ensureMonitoring([.taproot])
            throw Refused()
        })
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot], "refused, and asked for by the merge")
    }

    func testATypeAMergeAddsWhileTheUserSelectsAnotherStaysOn() async {
        struct Refused: Error {}
        settings.selectedAddressType = .nestedSegwit
        settings.addressTypesToMonitor = [.nativeSegwit, .nestedSegwit]
        let isRefused = await !settings.updateAddressType(.legacy, changeOnNode: { [settings] in
            settings.ensureMonitoring([.taproot])
            throw Refused()
        })
        XCTAssertTrue(isRefused)
        XCTAssertEqual(settings.selectedAddressType, .nestedSegwit)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .nestedSegwit, .taproot], "refused")

        // The node doesn't watch the merged type yet.
        settings.addressTypesToMonitor = [.nativeSegwit, .nestedSegwit]
        let isChanged = await settings.updateAddressType(.legacy, changeOnNode: { [settings] in settings.ensureMonitoring([.taproot]) })
        XCTAssertTrue(isChanged)
        XCTAssertEqual(settings.selectedAddressType, .legacy)
        XCTAssertEqual(Set(settings.addressTypesToMonitor), Set(AddressScriptType.allAddressTypes), "changed")
    }

    func testTheBalanceOfATypeThatStaysAnywayIsNotAskedFor() async throws {
        let reservations = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults())
        await reservations.restoreBackup(["taproot": 3])
        settings.monitorAllAddressTypes()
        var asked: Set<AddressScriptType> = []

        await settings.pruneEmptyAddressTypesAfterRestore(reservations: reservations) {
            asked.insert($0)
            return 0
        }

        XCTAssertEqual(asked, [.legacy, .nestedSegwit])
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot])
    }

    func testATypeAMergeIsAboutToReserveAnAddressOfStaysOn() async throws {
        let reservations = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults())
        settings.monitorAllAddressTypes()

        // A merge asks for the type first and saves its reservations after that.
        await settings.pruneEmptyAddressTypesAfterRestore(reservations: reservations) { [settings] _ in
            settings.ensureMonitoring([.taproot])
            return 0
        }
        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot])

        await settings.pruneEmptyAddressTypesAfterRestore(reservations: reservations) { _ in 0 }
        XCTAssertEqual(settings.addressTypesToMonitor, [.nativeSegwit], "An empty type nobody asks for goes")
    }

    func testATypeTheOtherPhoneGaveAnAddressOfIsWatchedAndRevealedOnceItsBackupJoins() async throws {
        let revealed = expectation(description: "The node moved to the Taproot address the other phone gave")
        let reservations = ReceiveAddressReservationStore(defaults: .standard, operations: .init(
            resolve: { _, index in "\(index)" },
            reveal: { addressType, index, _ in
                if addressType == .taproot, index == 4 {
                    revealed.fulfill()
                }
            }
        ))
        settings.addressTypesToMonitor = [.nativeSegwit]
        var additions = BackupMerge.WalletAdditions()
        additions.reservedReceiveIndexCeilings = ["nativeSegwit": 2]
        additions.givenAddresses = ["contact": [PaykitGivenAddress(addressType: "taproot", receiveIndex: 4)]]

        try await BackupService.applyMergedWallet(additions, reservations: reservations)

        XCTAssertEqual(Set(settings.addressTypesToMonitor), [.nativeSegwit, .taproot])
        await fulfillment(of: [revealed], timeout: 5)

        settings.addressTypesToMonitor = [.nativeSegwit]
        try await BackupService.applyMergedWallet(additions, reservations: reservations)
        XCTAssertEqual(settings.addressTypesToMonitor, [.nativeSegwit], "A type the user turned off stays off until it is given out again")
    }

    func testAWipeEndsWhatAMergeStillDoesOnTheNodeBeforeTheNextWalletRuns() async throws {
        let reachedNextWallet = expectation(description: "The next wallet's node was touched")
        reachedNextWallet.isInverted = true
        reachedNextWallet.assertForOverFulfill = false
        let wiped = expectation(description: "Wiped while the first type was added")
        wiped.assertForOverFulfill = false
        let isWiped = OSAllocatedUnfairLock(initialState: false)
        let touchNode: @Sendable () -> Void = {
            if isWiped.withLock({ $0 }) {
                reachedNextWallet.fulfill()
            }
        }
        let reservations = ReceiveAddressReservationStore(defaults: .standard, operations: .init(
            resolve: { _, index in "\(index)" },
            reveal: { _, _, _ in touchNode() }
        ))
        settings.addressTypesToMonitor = [.nativeSegwit]
        var additions = BackupMerge.WalletAdditions()
        additions.reservedReceiveIndexCeilings = ["taproot": 4, "legacy": 2]

        try await BackupService.applyMergedWallet(additions, reservations: reservations, monitorOnNode: { _, _ in
            touchNode()
            await reservations.clear()
            await reservations.restoreBackup(["nativeSegwit": 3])
            isWiped.withLock { $0 = true }
            wiped.fulfill()
        })

        await fulfillment(of: [wiped], timeout: 5)
        await fulfillment(of: [reachedNextWallet], timeout: 0.5)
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

    func testResetToDefaultsReloadsServerStateAfterPreferencesAreCleared() async {
        let oldServer = ElectrumServer(host: "old.example.com", port: 50001, protocolType: .tcp)
        settings.electrumConfigService.saveServerConfig(oldServer)
        settings.electrumCurrentServer = oldServer
        settings.electrumHost = "unsaved.example.com"
        settings.electrumPort = "50002"
        settings.electrumSelectedProtocol = .ssl
        settings.electrumIsConnected = true
        settings.electrumIsLoading = true

        settings.rgsConfigService.saveServerUrl("https://old.example.com")
        settings.rgsServerUrl = "https://unsaved.example.com"
        settings.rgsIsLoading = true
        settings.rgsUrlIsValid = true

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
        XCTAssertEqual(settings.rgsServerUrl, settings.rgsConfigService.getDefaultServerUrl())
        XCTAssertFalse(settings.rgsIsLoading)
        XCTAssertFalse(settings.rgsUrlIsValid, "Discard the previous URL's validation until the default is checked")

        let expectedValidity = settings.isValidRgsUrl(settings.rgsServerUrl)
        let defaultUrlValidated = expectation(description: "Validate the default RGS URL after reset")
        let cancellable = settings.$rgsUrlIsValid
            .dropFirst()
            .first()
            .sink { _ in defaultUrlValidated.fulfill() }
        defer { cancellable.cancel() }

        await fulfillment(of: [defaultUrlValidated], timeout: 3)

        XCTAssertEqual(settings.rgsUrlIsValid, expectedValidity)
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
