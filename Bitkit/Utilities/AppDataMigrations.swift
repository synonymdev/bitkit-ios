import Foundation

/// Runs one-time app data migrations in order using a single schema version.
/// Add new migrations by adding a step in `run()` and bumping the version.
enum AppDataMigrations {
    static let versionKey = "appDataSchemaVersion"
    /// The version the first launch that ran the migrations found, kept across the launches a locked keychain retries,
    /// so a first install stays one after earlier steps persisted a version.
    static let firstRunVersionKey = "appDataSchemaVersionAtFirstRun"

    /// Call once at app launch (before feature code loads migrated state).
    static func run(
        defaults: UserDefaults = .standard,
        deleteLegacyKeychainEntries: () throws -> Void = Keychain.deleteLegacyEntries,
        hasPubkySession: () throws -> Bool = { try Keychain.exists(key: .paykitSession) }
    ) {
        let current = defaults.integer(forKey: versionKey)
        if defaults.object(forKey: firstRunVersionKey) == nil {
            defaults.set(current, forKey: firstRunVersionKey)
        }

        if current < 1 {
            migration1(defaults: defaults)
            defaults.set(1, forKey: versionKey)
        }

        // Migration 2 moved a Paykit v0.1 setting, which Paykit v0.2 does not read.

        // Migration 3: Show Paykit to every wallet once. A stored off came from 2.x wipes or the Dev Settings switch, before
        // Paykit was public. An off set after 3.2 ran this stays.
        if current < 3 {
            defaults.removeObject(forKey: PaykitUISwitch.key)
            defaults.set(3, forKey: versionKey)
        }

        // 3.2 left the same mark for endpoints it still had to publish. Only with sharing off is it a removal the user asked
        // for. Before migration 4, which switches sharing off.
        if current < 6, defaults.bool(forKey: publicPaykitPublishingEnabledKey) {
            defaults.removeObject(forKey: publicPaykitCleanupPendingKey)
        }

        if current < 4 {
            migration4(defaults: defaults)
            defaults.set(4, forKey: versionKey)
        }

        if current < 5 {
            // A keychain that cannot be read yet (before the first unlock) is tried again on the next launch.
            guard (try? deleteLegacyKeychainEntries()) != nil else { return }
            defaults.set(5, forKey: versionKey)
        }

        // Migration 6: an update from a version with Paykit v0.1 whose Pubky session is still here owes the removal of that
        // identity's v0.1 endpoints (`PaykitV01Endpoints.removeOnce`). A first install owes none: a keychain an earlier
        // install left is not this one's.
        if current < 6 {
            if defaults.integer(forKey: firstRunVersionKey) > 0 {
                guard let hasSession = try? hasPubkySession() else { return }
                if hasSession {
                    defaults.set(true, forKey: PaykitV01Endpoints.owedKey)
                }
            }
            // 3.2 backed up only the highest index it gave contacts. Who got which address goes up now, not at the next change.
            if defaults.data(forKey: ReceiveAddressReservationStore.defaultsKey) != nil {
                BackupService.markWalletBackupRequiredBeforeObservation(defaults: defaults)
            }
            // 3.2's own pending removal stays marked beside the owed one, which then waits for no Paykit wallet.
            if !defaults.bool(forKey: PaykitV01Endpoints.owedKey) {
                defaults.removeObject(forKey: publicPaykitCleanupPendingKey)
            }
            defaults.set(6, forKey: versionKey)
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

    static let publicPaykitPublishingEnabledKey = "sharesPublicPaykitEndpoints"
    static let publicPaykitConfirmedKey = "hasConfirmedPublicPaykitEndpoints"
    static let publicPaykitCleanupPendingKey = "publicPaykitCleanupPending"

    /// Migration 4: Paykit v0.1 public sharing may have published the cached receive address, so Receive must not offer it again.
    private static func migration4(defaults: UserDefaults) {
        let hasPublicPublishedState = defaults.bool(forKey: publicPaykitPublishingEnabledKey) ||
            !(defaults.string(forKey: "publicPaykitBolt11") ?? "").isEmpty
        if hasPublicPublishedState ||
            defaults.bool(forKey: publicPaykitConfirmedKey) ||
            defaults.bool(forKey: publicPaykitCleanupPendingKey),
           let address = defaults.string(forKey: "onchainAddress"), !address.isEmpty
        {
            var addresses = Set(defaults.stringArray(forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey) ?? [])
            addresses.insert(address)
            defaults.set(addresses.sorted(), forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey)
            BackupService.markWalletBackupRequiredBeforeObservation(defaults: defaults)
            defaults.removeObject(forKey: "onchainAddress")
        }
        // The combined contact setting did not express consent to public publication.
        defaults.set(false, forKey: publicPaykitPublishingEnabledKey)
        defaults.removeObject(forKey: "publicPaykitBolt11")
        defaults.removeObject(forKey: "publicPaykitBolt11PaymentHash")
        defaults.removeObject(forKey: "publicPaykitBolt11ExpiresAt")
    }
}
