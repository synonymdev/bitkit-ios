import Foundation

/// Runs one-time app data migrations in order using a single schema version.
/// Add new migrations by adding a step in `run()` and bumping the version.
enum AppDataMigrations {
    static let versionKey = "appDataSchemaVersion"

    /// Call once at app launch (before feature code loads migrated state).
    static func run(
        defaults: UserDefaults = .standard,
        deleteLegacyKeychainEntries: () throws -> Void = Keychain.deleteLegacyEntries
    ) {
        let current = defaults.integer(forKey: versionKey)

        if current < 1 {
            migration1(defaults: defaults)
            defaults.set(1, forKey: versionKey)
        }

        // Migrations 2 to 4 moved Paykit v0.1 settings, which Paykit v0.2 does not read.
        if current < 4 {
            defaults.set(4, forKey: versionKey)
        }

        if current < 5 {
            // A keychain that cannot be read yet (before the first unlock) is tried again on the next launch.
            guard (try? deleteLegacyKeychainEntries()) != nil else { return }
            defaults.set(5, forKey: versionKey)
        }
    }

    /// Migration 1: Move suggestions into widgets
    private static func migration1(defaults: UserDefaults) {
        let key = "savedWidgets"
        guard let data = defaults.data(forKey: key), !data.isEmpty,
              var list = try? JSONDecoder().decode([SavedWidget].self, from: data) else { return }
        if list.contains(where: { $0.type == .suggestions }) {
            return
        }
        list.insert(SavedWidget(type: .suggestions), at: 0)
        if let encoded = try? JSONEncoder().encode(list) {
            defaults.set(encoded, forKey: key)
        }
    }
}
