@testable import Bitkit
import XCTest

final class AppDataMigrationsTests: XCTestCase {
    func testUpgradeRunsToLatestSchema() throws {
        let defaults = try makeIsolatedDefaults()

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { false })

        XCTAssertEqual(defaults.integer(forKey: AppDataMigrations.versionKey), 6)
    }

    func testLegacyKeychainCleanupIsRetriedUntilItSucceeds() throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set(4, forKey: AppDataMigrations.versionKey)
        struct KeychainLocked: Error {}

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: { throw KeychainLocked() })
        XCTAssertEqual(defaults.integer(forKey: AppDataMigrations.versionKey), 4, "A locked keychain is tried again on the next launch")

        var deletions = 0
        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: { deletions += 1 }, hasPubkySession: { false })
        XCTAssertEqual(deletions, 1)
        XCTAssertEqual(defaults.integer(forKey: AppDataMigrations.versionKey), 6)

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: { deletions += 1 }, hasPubkySession: { false })
        XCTAssertEqual(deletions, 1, "The cleanup runs once")
    }

    func testAnOffFromBefore32ShowsPaykitOnceAndALaterOffStays() throws {
        for (version, isOn) in [(0, true), (1, true), (2, true), (3, false), (5, false), (6, false)] {
            let defaults = try makeIsolatedDefaults()
            defaults.set(version, forKey: AppDataMigrations.versionKey)
            let paykit = PaykitUISwitch(defaults: defaults)
            paykit.isOn = false

            AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { true })
            XCTAssertEqual(paykit.isOn, isOn, "version \(version)")

            paykit.isOn = false
            AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { true })
            XCTAssertFalse(paykit.isOn, "The next start leaves the switch alone")
        }
    }

    func testAnUpdateWithAPubkySessionOwesTheV01EndpointRemovalAndAFirstInstallDoesNot() throws {
        for (version, hasSession, owed) in [(4, true, true), (4, false, false), (0, true, false)] {
            let defaults = try makeIsolatedDefaults()
            defaults.set(version, forKey: AppDataMigrations.versionKey)

            AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { hasSession })

            XCTAssertEqual(defaults.bool(forKey: PaykitV01Endpoints.owedKey), owed, "version \(version), session \(hasSession)")
        }
    }

    func testAFirstInstallWhoseKeychainWasLockedStillOwesNoV01EndpointRemoval() throws {
        struct KeychainLocked: Error {}
        let defaults = try makeIsolatedDefaults()

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: { throw KeychainLocked() }, hasPubkySession: { true })
        XCTAssertEqual(defaults.integer(forKey: AppDataMigrations.versionKey), 4)
        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { true })

        XCTAssertFalse(defaults.bool(forKey: PaykitV01Endpoints.owedKey), "A keychain an earlier install left is not this one's")
    }

    func testPublicSharingUpgradeRequiresNewConsentAndQuarantinesReceiveAddress() throws {
        let publishingKey = AppDataMigrations.publicPaykitPublishingEnabledKey
        let defaults = try makeIsolatedDefaults()
        defaults.set(3, forKey: AppDataMigrations.versionKey)
        defaults.set(true, forKey: publishingKey)
        defaults.set(true, forKey: AppDataMigrations.publicPaykitConfirmedKey)
        defaults.set("published-address", forKey: "onchainAddress")
        defaults.set("public-invoice", forKey: "publicPaykitBolt11")

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { false })

        XCTAssertFalse(defaults.bool(forKey: publishingKey))
        XCTAssertNil(defaults.object(forKey: AppDataMigrations.publicPaykitCleanupPendingKey), "Migration 6 owes the removal instead")
        XCTAssertTrue(defaults.bool(forKey: AppDataMigrations.publicPaykitConfirmedKey))
        XCTAssertNil(defaults.string(forKey: "onchainAddress"))
        XCTAssertNil(defaults.string(forKey: "publicPaykitBolt11"))
        XCTAssertEqual(defaults.stringArray(forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey), ["published-address"])
        XCTAssertNotNil(defaults.data(forKey: "backupStatuses"), "The quarantined address must reach the wallet backup")

        defaults.set(true, forKey: publishingKey)
        defaults.set("ordinary-address", forKey: "onchainAddress")
        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { false })
        XCTAssertTrue(defaults.bool(forKey: publishingKey))
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), "ordinary-address")
    }

    func testAnUpdateBacksUpWhichContactGotWhichAddressOnce() throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set(5, forKey: AppDataMigrations.versionKey)
        defaults.set(Data("{}".utf8), forKey: ReceiveAddressReservationStore.defaultsKey)

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { false })
        XCTAssertNotNil(defaults.data(forKey: "backupStatuses"), "3.2 backed up only the highest index")

        defaults.removeObject(forKey: "backupStatuses")
        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { false })
        XCTAssertNil(defaults.data(forKey: "backupStatuses"))
    }

    func testWalletWithoutPublicationKeepsItsReceiveAddressDuringUpgrade() throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set("ordinary-address", forKey: "onchainAddress")
        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { false })
        XCTAssertFalse(defaults.bool(forKey: AppDataMigrations.publicPaykitPublishingEnabledKey))
        XCTAssertFalse(defaults.bool(forKey: AppDataMigrations.publicPaykitCleanupPendingKey))
        XCTAssertNil(defaults.stringArray(forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey))
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), "ordinary-address")
        XCTAssertNil(defaults.data(forKey: "backupStatuses"))
    }

    func testLegacyConsentOrPendingRemovalStillQueuesPublicCleanup() throws {
        for evidenceKey in [AppDataMigrations.publicPaykitConfirmedKey, AppDataMigrations.publicPaykitCleanupPendingKey] {
            let defaults = try makeIsolatedDefaults()
            defaults.set(3, forKey: AppDataMigrations.versionKey)
            defaults.set(true, forKey: evidenceKey)
            defaults.set("legacy-public-address", forKey: "onchainAddress")
            AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {}, hasPubkySession: { false })
            XCTAssertFalse(defaults.bool(forKey: AppDataMigrations.publicPaykitPublishingEnabledKey))
            XCTAssertNil(defaults.object(forKey: AppDataMigrations.publicPaykitCleanupPendingKey), "Migration 6 owes the removal instead")
            XCTAssertNil(defaults.string(forKey: "onchainAddress"))
            XCTAssertEqual(defaults.stringArray(forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey), ["legacy-public-address"])
        }
    }
}
