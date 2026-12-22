import Foundation

// bitkit-core's calls that read what Bitkit 3.2 kept in Paykit v0.1, with the names and types of the release that adds them.
// Until this app uses that release they answer that it can't be read now. This file goes with them.

struct LegacyPaykitBackup {
    /// Without the blocked people.
    var contacts: [LegacyPaykitContact]
    /// Raw z32 keys.
    var blockedPublicKeys: [String]
    var paymentAttempts: [LegacyPaykitPaymentAttempt]
    var receipts: [LegacyPaykitReceipt]
}

struct LegacyPaykitContact {
    /// Raw z32 key.
    var publicKey: String
    /// The name the user gave.
    var label: String?
    /// The public profile's name.
    var displayName: String?
}

struct LegacyPaykitPaymentAttempt {
    var counterparty: String
    var paymentRequestId: String
    var periodStartsAt: String?
    var periodEndsAt: String?
    var attemptId: String
    var amount: String
    var asset: String
    var admittedAt: String
    var outcome: LegacyPaykitPaymentOutcome
}

enum LegacyPaykitPaymentOutcome {
    case unresolved
    case succeeded
    case failed
}

struct LegacyPaykitReceipt {
    var counterparty: String
    var appId: String
    var receiptId: String
    var paymentReference: String
    var paymentRequestId: String?
    var periodStartsAt: String?
    var periodEndsAt: String?
    var paymentEndpointIdentifier: String?
    var amount: String?
    var asset: String?
    var preparedLocally: Bool
    var recordedAt: String
}

enum LegacyPaykitBackupError: Error {
    case InvalidBackup
    case UnsupportedVersion
    case IdentityMismatch
    case StateUnavailable
}

/// Reads the state a 3.2 wallet backup carries. Input and result are private, so neither is ever logged.
func readLegacyPaykitBackup(sdkStateHex _: String, expectedPublicKey _: String) throws -> LegacyPaykitBackup {
    throw LegacyPaykitBackupError.StateUnavailable
}

/// Fetches the state 3.2 kept on the identity's homeserver, nil when there is none. `minimumGeneration` is the highest key
/// generation 3.2 saved, or 1.
func fetchLegacyPaykitState(
    expectedPublicKey _: String, secretKeyHex _: String, minimumGeneration _: UInt64
) async throws -> LegacyPaykitBackup? {
    throw LegacyPaykitBackupError.StateUnavailable
}
