@testable import Bitkit
import XCTest

final class AppDataMigrationsTests: XCTestCase {
    func testUpgradeRunsToLatestSchema() throws {
        let defaults = try makeIsolatedDefaults()

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: {})

        XCTAssertEqual(defaults.integer(forKey: AppDataMigrations.versionKey), 5)
    }

    func testLegacyKeychainCleanupIsRetriedUntilItSucceeds() throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set(4, forKey: AppDataMigrations.versionKey)
        struct KeychainLocked: Error {}

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: { throw KeychainLocked() })
        XCTAssertEqual(defaults.integer(forKey: AppDataMigrations.versionKey), 4, "A locked keychain is tried again on the next launch")

        var deletions = 0
        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: { deletions += 1 })
        XCTAssertEqual(deletions, 1)
        XCTAssertEqual(defaults.integer(forKey: AppDataMigrations.versionKey), 5)

        AppDataMigrations.run(defaults: defaults, deleteLegacyKeychainEntries: { deletions += 1 })
        XCTAssertEqual(deletions, 1, "The cleanup runs once")
    }
}
