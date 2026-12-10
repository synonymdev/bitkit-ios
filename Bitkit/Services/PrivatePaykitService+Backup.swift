import Foundation
import enum Paykit.PaykitError

/// The stored identity is still signing in, so the wallet backup waits for it.
struct WalletBackupIdentityPending: Error {}

// MARK: - Backup

extension PrivatePaykitService {
    func backupSnapshot(
        sdkService: PaykitSdkService = .shared,
        hasStoredIdentity: @Sendable () throws -> Bool = { try PubkyProfileManager.hasStoredIdentityForBackup() },
        isRestorationSettled: @Sendable () -> Bool = { PubkyProfileManager.isSessionRestorationSettled },
        storedState: () async throws -> String?
    ) async throws -> (state: String?, sdkVersion: UInt64) {
        // The stored state is read from VSS, so it is read after the profile operation ends, never while holding it.
        let snapshot: (state: String?, sdkVersion: UInt64, useStoredState: Bool) = try await profileAdmission.withOperation {
            let initialSdkVersion = await sdkService.backupStateVersion
            let publicKey: String?
            do {
                publicKey = try await sdkService.currentPublicKey()
            } catch {
                // A saved session that cannot be restored, or state saved by a newer Paykit, throws here instead of returning nil.
                guard Self.isUnusableIdentity(error), try hasStoredIdentity() else { throw error }
                guard isRestorationSettled() else { throw WalletBackupIdentityPending() }
                return (nil, initialSdkVersion, true)
            }
            guard publicKey != nil else {
                guard try hasStoredIdentity() else { return (nil, initialSdkVersion, false) }
                // A nil state would clear Paykit on restore. While the identity can still sign in, wait for it; once it cannot,
                // keep the stored Paykit state, which no Paykit operation can have changed since, and back up everything else.
                guard isRestorationSettled() else { throw WalletBackupIdentityPending() }
                return (nil, initialSdkVersion, true)
            }
            // Wallet backups may be required before broadcast; they cannot wait for payment to finish.
            let exported = try await sdkService.exportBackupSnapshot(priority: .interactive)
            let backup = Backup(
                sdkState: exported.state,
                consumedPrivatePaymentListVersions: state.contacts.compactMapValues { contactState in
                    contactState.consumedPrivatePaymentListVersion
                },
                consumedPrivatePaymentListOwners: state.contacts.compactMapValues { contactState in
                    contactState.consumedPrivatePaymentListVersion == nil ? nil : contactState.consumedPrivatePaymentListOwner
                }
            )
            let data = try JSONEncoder().encode(backup)
            guard let encoded = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileWriteInapplicableStringEncoding)
            }
            return (encoded, exported.version, false)
        }
        guard snapshot.useStoredState else { return (snapshot.state, snapshot.sdkVersion) }
        return try await (storedState(), snapshot.sdkVersion)
    }

    private static func isUnusableIdentity(_ error: Error) -> Bool {
        if case PaykitError.Identity = error {
            return true
        }
        return error.isPaykitStateFromNewerVersion()
    }

    func restoreBackup(_ backup: String?) async throws {
        return try await profileAdmission.withOperation {
            invalidateContactPreparation()
            unavailableLinkRetryAt.removeAll()
            let decoded = try backup.map { try JSONDecoder().decode(Backup.self, from: Data($0.utf8)) }
            if let decoded {
                // Wallet restore must not rewind the identity's live state or Noise counters.
                try Keychain.upsert(key: .paykitRecoveryBackup, data: Data(decoded.sdkState.utf8))
            }
            privatePaymentListConsumptions.removeAll()
            state = PrivatePaykitState(contacts: [:])
            knownSavedContactKeys.removeAll()
            if let decoded {
                for (publicKey, versions) in decoded.consumedPrivatePaymentListVersions {
                    state.contacts[publicKey, default: ContactState()].consumedPrivatePaymentListVersion = versions
                    state.contacts[publicKey]?.consumedPrivatePaymentListOwner = decoded.consumedPrivatePaymentListOwners?[publicKey]
                }
            } else {
                await PaykitSdkService.shared.clearState()
            }
            Self.setContactSharingCleanupPending(false)
            Self.clearDeletedContactCleanupPending()
            persistState(markWalletBackup: true)
        }
    }
}
