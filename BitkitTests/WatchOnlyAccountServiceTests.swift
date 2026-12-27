@testable import Bitkit
import BitkitCore
import CryptoKit
import LDKNode
import Paykit
import XCTest

private let testXpub =
    "tpubDDWohsp5dx2iMJ9N7iHbgAEDhH4BJB9NWW1fEW3yA3AFNDREmpzteCXNqppMLUmKFY5q5e3" +
    "PXtS5CuqWCQbYcGhpPqYAgQSYdwknW9J6sQv"
private let alternateTestXpub =
    "tpubDCgMbrEACV32r3jqiWn685Ni6Z8vkPtVn73Pv5ZvyXkwh4iFbrpcrXXPvtJhiCvHvRvZY6dXU" +
    "gKt8aZEPpo4tRpHkNC7jR9B7JVZo8kFxCz"
private let testSerializedXpubHex =
    "043587cf03caafd489800000004b5fcc4a5fe210d9fba6616b4db1d025237dd7f035101f11f562401bc7104699" +
    "02e0bf22b51a6a49e0b149b995670d0ed9bb1fd99417748bacefba88fae655572d"
private let mainnetTestXpub =
    "xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8" +
    "YtGqsefD265TMg7usUDFdp6W1EGMcet8"
private let mainnetSerializedXpubHex =
    "0488b21e000000000000000000873dff81c02f525623fd1fe5167eac3a55a049de3d314bb42ee227ffed37d508" +
    "0339a36013301597daef41fbe593a02cc513d0b55527ec2df1050e2e8ff49c85c2"
/// Base58check over version(4) ‖ 74 zero bytes: decodes cleanly, but its key is not on the curve.
private let offCurveKeyXpub =
    "xpub661MyMwAqRbcEYS8w7XLSVeEsBXy79zSzH1J8vCdxAZningWLdN3zgtU6LBpB85b3D2yc8sfvZU" +
    "521AAwdZafEz7mnzBBsz4wKY5e4cp9LB"

final class WatchOnlyAccountServiceTests: XCTestCase {
    func testCombinedCompanionClaimMatchesWireFixture() throws {
        // Same wire vector as Paykit Server's bitkit-combined-claim-v1.json.
        let account = Data([1, 1, 2, 3, 4, 0]) + Data(repeating: 9, count: 78)
        let secret = Data(repeating: 11, count: 32)
        let key = try PaykitIdentitySecretKey(bytes: secret, keyGeneration: 0x0102_0304_0506_0708)

        let claim = try XCTUnwrap(PubkyAuthClaim(rawValue: "paykit-access-v1.watch-only-account-v1"))
        let payload = try claim.encode(accountPayload: account, paykitKey: key)
        let expected = (
            "01010203040009090909090909090909090909090909090909090909090909090909090909090909" +
                "09090909090909090909090909090909090909090909090909090909090909090909090909090909" +
                "0909090901020304050607080b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b" +
                "0b0b0b0b"
        ).hexaData

        XCTAssertEqual(payload, expected)
        XCTAssertEqual(payload.count, 124)
        XCTAssertEqual(payload.prefix(84), account)
        XCTAssertEqual(payload.subdata(in: 84 ..< 92), Data([1, 2, 3, 4, 5, 6, 7, 8]))
        XCTAssertEqual(payload.suffix(32), secret)
        let reorderedClaim = try XCTUnwrap(PubkyAuthClaim(rawValue: "watch-only-account-v1.paykit-access-v1"))
        XCTAssertEqual(try reorderedClaim.encode(accountPayload: account, paykitKey: key), payload)
        XCTAssertThrowsError(try claim.encode(accountPayload: Data(), paykitKey: key))
        XCTAssertThrowsError(try claim.encode(accountPayload: account, paykitKey: nil))
        XCTAssertThrowsError(try claim.encode(accountPayload: nil, paykitKey: key))
    }

    func testIndependentClaimsExportOnlyRequestedMaterial() throws {
        let account = try WatchOnlyAccountClaimCodec.encode(record: makeRecord(accountIndex: 42, xpub: testXpub))
        let secret = Data(repeating: 7, count: 32)
        let key = try PaykitIdentitySecretKey(bytes: secret, keyGeneration: 3)
        let paykitPayload = try PubkyAuthClaim.paykitAccessV1.encode(accountPayload: nil, paykitKey: key)
        XCTAssertEqual(paykitPayload, Data([1, 0, 0, 0, 0, 0, 0, 0, 3]) + secret)
        XCTAssertEqual(try PubkyAuthClaim.watchOnlyAccountV1.encode(accountPayload: account, paykitKey: nil), account)
        XCTAssertThrowsError(try PubkyAuthClaim.watchOnlyAccountV1.encode(accountPayload: account, paykitKey: key))
        XCTAssertThrowsError(try PubkyAuthClaim.paykitAccessV1.encode(accountPayload: account, paykitKey: key))
        XCTAssertThrowsError(try PubkyAuthClaim.paykitAccessV1.encode(accountPayload: nil, paykitKey: nil))
    }

    func testUnsignedClaimContainsExactAccountMetadata() throws {
        let rawXpub = testSerializedXpubHex.hexaData
        let record = makeRecord(accountIndex: 42, xpub: testXpub)

        let payload = try WatchOnlyAccountClaimCodec.encode(record: record)

        XCTAssertEqual(payload.count, 84)
        XCTAssertEqual(payload.count, WatchOnlyAccountClaimCodec.payloadLength)
        XCTAssertEqual(payload[0], WatchOnlyAccountClaimCodec.version)
        XCTAssertEqual(payload[5], WatchOnlyAccountClaimCodec.nativeSegwitAddressType)
        XCTAssertEqual(payload.subdata(in: 6 ..< 84), rawXpub)

        let accountIndex = payload[1 ..< 5].reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
        XCTAssertEqual(accountIndex, 42)
    }

    func testUnsignedClaimRejectsInvalidBase58CheckChecksum() throws {
        let invalidXpub = String(testXpub.dropLast()) + (testXpub.last == "1" ? "2" : "1")

        XCTAssertThrowsError(try WatchOnlyAccountClaimCodec.encode(record: makeRecord(accountIndex: 1, xpub: invalidXpub))) {
            XCTAssertEqual($0 as? WatchOnlyAccountError, .invalidExtendedPublicKey)
        }
    }

    // MARK: - accountXpub(fromDescriptor:network:)

    /// BIP84 test vector ("abandon … about", m/84'/0'/0') with xpub and tpub version bytes.
    private let bip84Account0Xpub =
        "xpub6CatWdiZiodmUeTDp8LT5or8nmbKNcuyvz7WyksVFkKB4RHwCD3XyuvPEbvqAQY3rAPshWcMLoP2fMFMKHPJ4ZeZXYVUhLv1VMrjPC7PW6V"
    private let bip84Account0Tpub =
        "tpubDCxX2sYFS5bDkSe5GKKYHjBW7tgyN1R3UchpLJvdbf54ohxeGRtd8MbDUe1cguVHe4vnK68DsuD5MXjxi9EXx16rb9EnNsaF5KT99CinaJz"
    /// m/84'/1'/1' of the same mnemonic with tpub version bytes, as ldk-node exports it on regtest; derived independently of bitkit-core.
    private let regtestAccount1Tpub =
        "tpubDC8msFGeGuwnP2xwTZBBZSie1BLgRAkJhgzpFYTdpGgZNzguXQhNDVWp7mJbHJUjQQvV2myLU9dkx67a7VAUnzY7yT7nvhHj7FgS4oNivvq"
    /// m/84'/0'/1' of the same mnemonic; ldk-node only accepts watch-only accounts from index 1. Derived independently of bitkit-core.
    private let mainnetAccount1Xpub =
        "xpub6CatWdiZiodmYVtWLtEQsAg1H9ooS1bmsJUBwQ83FE1Fyk386FWcyicJgEZv3quZSJKA5dh5Lo2PbubMGxCfZtRthV6ST2qquL9w3HSzcUn"
    private let abandonMnemonic =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    func testAccountXpubKeepsMainnetVersionOnBitcoin() throws {
        let descriptor = "wpkh([73c5da0a/84'/0'/0']\(bip84Account0Xpub)/0/*)"

        XCTAssertEqual(try WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor: descriptor, network: .bitcoin), bip84Account0Xpub)
    }

    func testAccountXpubUsesTpubVersionOnTestNetworks() throws {
        let descriptor = "wpkh([73c5da0a/84'/1'/0']\(bip84Account0Xpub)/0/*)"

        XCTAssertEqual(try WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor: descriptor, network: .regtest), bip84Account0Tpub)
        XCTAssertEqual(try WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor: descriptor, network: .testnet), bip84Account0Tpub)
    }

    func testAccountXpubRejectsDescriptorWithoutXpub() {
        XCTAssertThrowsError(try WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor: "wpkh(tpubABC/0/*)", network: .regtest)) {
            XCTAssertEqual($0 as? WatchOnlyAccountError, .invalidExtendedPublicKey)
        }
    }

    func testCoreDerivationMatchesTheRegtestAccountXpubLdkNodeExports() throws {
        let descriptor = try BitkitCore.deriveOnchainDescriptor(
            mnemonicPhrase: abandonMnemonic,
            network: .regtest,
            bip39Passphrase: nil,
            accountType: .nativeSegwit,
            accountIndex: 1
        )

        XCTAssertEqual(try WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor: descriptor, network: .regtest), regtestAccount1Tpub)
    }

    func testCoreDerivationMatchesTheMainnetAccountXpub() throws {
        let descriptor = try BitkitCore.deriveOnchainDescriptor(
            mnemonicPhrase: abandonMnemonic,
            network: .bitcoin,
            bip39Passphrase: nil,
            accountType: .nativeSegwit,
            accountIndex: 1
        )

        XCTAssertEqual(try WatchOnlyAccountClaimCodec.accountXpub(fromDescriptor: descriptor, network: .bitcoin), mainnetAccount1Xpub)
    }

    // MARK: - serializedXpub

    /// Vectors below are bitkit-core's own, from `src/modules/onchain/extended_pubkey.rs` @ v0.4.2,
    /// so the local decode stays byte-compatible with the FFI it replaces.
    func testSerializedXpubMatchesCoreVectorForMainnetXpub() throws {
        let serialized = try WatchOnlyAccountClaimCodec.serializedXpub(mainnetTestXpub)

        XCTAssertEqual(serialized.count, WatchOnlyAccountClaimCodec.serializedXpubLength)
        XCTAssertEqual(serialized, mainnetSerializedXpubHex.hexaData)
    }

    func testSerializedXpubMatchesCoreVectorForTestnetTpub() throws {
        let serialized = try WatchOnlyAccountClaimCodec.serializedXpub(testXpub)

        XCTAssertEqual(serialized.count, WatchOnlyAccountClaimCodec.serializedXpubLength)
        XCTAssertEqual(serialized, testSerializedXpubHex.hexaData)
    }

    func testSerializedXpubRejectsInvalidBase58Character() throws {
        // '0' is not in the base58 alphabet.
        let invalidXpub = "0" + mainnetTestXpub.dropFirst()

        XCTAssertThrowsError(try WatchOnlyAccountClaimCodec.serializedXpub(invalidXpub)) {
            XCTAssertEqual($0 as? WatchOnlyAccountError, .invalidExtendedPublicKey)
        }
    }

    func testSerializedXpubRejectsInvalidChecksum() throws {
        let invalidXpub = String(mainnetTestXpub.dropLast()) + "1"

        XCTAssertThrowsError(try WatchOnlyAccountClaimCodec.serializedXpub(invalidXpub)) {
            XCTAssertEqual($0 as? WatchOnlyAccountError, .invalidExtendedPublicKey)
        }
    }

    func testSerializedXpubRejectsWellFormedPayloadWithKeyOffTheCurve() throws {
        // Valid base58check over a 78-byte payload whose 33-byte key is all zeros, so it decodes
        // cleanly but is not a point on secp256k1. Guards the parse step, not just the checksum.
        XCTAssertThrowsError(try WatchOnlyAccountClaimCodec.serializedXpub(offCurveKeyXpub)) {
            XCTAssertEqual($0 as? WatchOnlyAccountError, .invalidExtendedPublicKey)
        }
    }

    func testSerializedXpubRejectsUnknownVersionBytes() throws {
        // Self-check the helper first: re-encoding under the original version must reproduce the
        // input exactly, so a failure below can only be the version bytes.
        let mainnetVersion: [UInt8] = [0x04, 0x88, 0xB2, 0x1E]
        XCTAssertEqual(reversioned(mainnetTestXpub, to: mainnetVersion), mainnetTestXpub)

        // A SLIP-132 zpub: well-formed base58check over 78 bytes with the same on-curve key,
        // differing *only* in its version bytes. rust-bitcoin's `Xpub::decode` — the FFI this
        // decoder replaced — fails it with `UnknownVersion`, so the local decode must too, rather
        // than emitting a claim the counterparty will reject.
        let zpub = try XCTUnwrap(reversioned(mainnetTestXpub, to: [0x04, 0xB2, 0x47, 0x46]))
        XCTAssertNotEqual(zpub, mainnetTestXpub)

        XCTAssertThrowsError(try WatchOnlyAccountClaimCodec.serializedXpub(zpub)) {
            XCTAssertEqual($0 as? WatchOnlyAccountError, .invalidExtendedPublicKey)
        }
    }

    /// Re-encode an extended key under different version bytes, keeping the rest of the payload and
    /// recomputing the base58check checksum, so the result differs only in version.
    private func reversioned(_ xpub: String, to version: [UInt8]) -> String? {
        guard let payload = try? WatchOnlyAccountClaimCodec.serializedXpub(xpub) else { return nil }
        let body = Data(version) + payload.dropFirst(4)
        let checksum = Data(SHA256.hash(data: Data(SHA256.hash(data: body)))).prefix(4)
        return base58Encode(body + checksum)
    }

    private func base58Encode(_ data: Data) -> String {
        let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
        var digits: [Int] = []
        for byte in data {
            var carry = Int(byte)
            for index in digits.indices {
                carry += digits[index] << 8
                digits[index] = carry % 58
                carry /= 58
            }
            while carry > 0 {
                digits.append(carry % 58)
                carry /= 58
            }
        }
        let leadingZeros = String(repeating: "1", count: data.prefix { $0 == 0 }.count)
        return leadingZeros + String(digits.reversed().map { alphabet[$0] })
    }

    func testSerializedXpubRejectsPayloadOfTheWrongLength() throws {
        // Base58check over 4 bytes: correct checksum, but nowhere near 78 bytes.
        XCTAssertThrowsError(try WatchOnlyAccountClaimCodec.serializedXpub("kz9795HmHu")) {
            XCTAssertEqual($0 as? WatchOnlyAccountError, .invalidExtendedPublicKey)
        }
    }

    func testRestorePreservesAllocatorHighWaterMarkWhileClearingUnrestoredReservation() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "first",
            defaults: defaults
        ), 1)
        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "second",
            defaults: defaults
        ), 2)

        try WatchOnlyAccountStore.restore([], defaults: defaults)

        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "first",
            defaults: defaults
        ), 3)
    }

    func testBackupRestoresPendingReservationAndHighWaterMark() throws {
        let sourceSuiteName = "WatchOnlyAccountServiceTests.source.\(UUID().uuidString)"
        let restoredSuiteName = "WatchOnlyAccountServiceTests.restored.\(UUID().uuidString)"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuiteName))
        let restoredDefaults = try XCTUnwrap(UserDefaults(suiteName: restoredSuiteName))
        defer {
            sourceDefaults.removePersistentDomain(forName: sourceSuiteName)
            restoredDefaults.removePersistentDomain(forName: restoredSuiteName)
        }

        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "pending",
            defaults: sourceDefaults
        ), 1)
        let snapshot = try WatchOnlyAccountStore.backupSnapshot(defaults: sourceDefaults)

        try WatchOnlyAccountStore.restore(
            snapshot.accounts,
            allocationState: snapshot.allocationState,
            defaults: restoredDefaults
        )

        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "pending",
            defaults: restoredDefaults
        ), 1)
        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "next",
            defaults: restoredDefaults
        ), 2)
    }

    func testRestoreKeepsMatchingLocalPendingReservation() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "pending",
            defaults: defaults
        ), 1)
        let snapshot = try WatchOnlyAccountStore.backupSnapshot(defaults: defaults)

        try WatchOnlyAccountStore.restore(
            snapshot.accounts,
            allocationState: snapshot.allocationState,
            defaults: defaults
        )

        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "pending",
            defaults: defaults
        ), 1)
    }

    func testRestoreSanitizesAccountsAndNormalizesIncompleteTracking() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let xpub = testXpub
        let pending = makeRecord(
            accountIndex: 1,
            xpub: xpub,
            isTrackingEnabled: true,
            requestFingerprint: "pending"
        )
        let authorizing = makeRecord(
            accountIndex: 2,
            xpub: xpub,
            isTrackingEnabled: false,
            setupState: .authorizing,
            requestFingerprint: "authorizing"
        )
        let activeDisabled = makeRecord(
            accountIndex: 3,
            xpub: xpub,
            isTrackingEnabled: false,
            setupState: .active,
            requestFingerprint: "active"
        )
        let duplicateSlot = makeRecord(
            accountIndex: 1,
            xpub: xpub,
            setupState: .active,
            requestFingerprint: "duplicate"
        )
        let invalid = makeRecord(accountIndex: 4, xpub: "invalid", requestFingerprint: "invalid")

        try WatchOnlyAccountStore.restore(
            [pending, authorizing, activeDisabled, duplicateSlot, invalid],
            defaults: defaults
        )

        let restored = try WatchOnlyAccountStore.load(defaults: defaults)
        XCTAssertEqual(restored.map(\.id), [pending.id, authorizing.id, activeDisabled.id])
        XCTAssertEqual(restored.map(\.isTrackingEnabled), [false, true, false])
    }

    func testRestoreBurnsIndexesFromDiscardedAccounts() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try WatchOnlyAccountStore.restore(
            [makeRecord(accountIndex: 8, xpub: "invalid", requestFingerprint: "invalid")],
            defaults: defaults
        )

        XCTAssertTrue(try WatchOnlyAccountStore.load(defaults: defaults).isEmpty)
        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "next",
            defaults: defaults
        ), 9)
    }

    func testRestorePreservesAuthorizingAccountOverBackupState() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let xpub = testXpub
        let local = makeRecord(
            accountIndex: 1,
            xpub: xpub,
            setupState: .authorizing,
            requestFingerprint: "request"
        )
        let restored = makeRecord(
            accountIndex: 1,
            xpub: xpub,
            setupState: .active,
            id: local.id,
            requestFingerprint: "request"
        )
        try WatchOnlyAccountStore.save([local], defaults: defaults)

        try WatchOnlyAccountStore.restore([restored], defaults: defaults)

        XCTAssertEqual(try WatchOnlyAccountStore.load(defaults: defaults), [local])
        let snapshot = try WatchOnlyAccountStore.backupSnapshot(defaults: defaults)
        XCTAssertEqual(snapshot.allocationState.pendingAccountIndexByRequest["0:request"], 1)
    }

    func testRestorePreservesLocalOwnerWhenBackupReusesItsSlot() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let local = makeRecord(
            accountIndex: 1,
            xpub: testXpub,
            setupState: .active,
            requestFingerprint: "local"
        )
        let conflictingBackup = makeRecord(
            accountIndex: 1,
            xpub: alternateTestXpub,
            setupState: .active,
            requestFingerprint: "restored"
        )
        try WatchOnlyAccountStore.save([local], defaults: defaults)

        try WatchOnlyAccountStore.restore([conflictingBackup], defaults: defaults)

        XCTAssertEqual(try WatchOnlyAccountStore.load(defaults: defaults), [local])
    }

    func testReconciliationClearsPendingUnloadsOnlyForCurrentWallet() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let xpub = testXpub
        let walletZero = makeRecord(accountIndex: 1, xpub: xpub, walletIndex: 0, setupState: .active)
        let walletOne = makeRecord(accountIndex: 1, xpub: xpub, walletIndex: 1, setupState: .active)
        try WatchOnlyAccountStore.save([walletZero, walletOne], defaults: defaults)
        try WatchOnlyAccountStore.restore([], defaults: defaults)

        try WatchOnlyAccountStore.finishReconciliation(walletIndex: 0, defaults: defaults)

        XCTAssertEqual(try WatchOnlyAccountStore.reconciliationSnapshot(defaults: defaults).managedAccounts, [walletOne])

        try WatchOnlyAccountStore.finishReconciliation(walletIndex: 1, defaults: defaults)
        XCTAssertTrue(try WatchOnlyAccountStore.reconciliationSnapshot(defaults: defaults).managedAccounts.isEmpty)
    }

    func testStartupTrackingIncludesEnabledActiveAndAuthorizingAccountsForCurrentWallet() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let xpub = testXpub
        try WatchOnlyAccountStore.save(
            [
                makeRecord(accountIndex: 1, xpub: xpub, setupState: .active),
                makeRecord(accountIndex: 2, xpub: xpub, isTrackingEnabled: false, setupState: .active),
                makeRecord(accountIndex: 3, xpub: xpub, walletIndex: 1, setupState: .active),
                makeRecord(accountIndex: 4, xpub: xpub, setupState: .pendingDelivery),
                makeRecord(accountIndex: 5, xpub: xpub, setupState: .authorizing),
            ],
            defaults: defaults
        )

        XCTAssertEqual(try WatchOnlyAccountStore.enabledAccounts(for: 0, defaults: defaults).map(\.accountIndex), [1, 5])
    }

    @MainActor
    func testEachSetupGetsANewAccountAndRetryReusesPendingAccount() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)

        let first = try await manager.prepareUnsignedClaim(authUrl: "pubkyauth:///?secret=one", name: "Store one")
        let retry = try await manager.prepareUnsignedClaim(authUrl: "pubkyauth:///?secret=one", name: "Changed")
        try await activateSetupAuthorization(manager: manager, id: first.0.id)
        let repeatedAfterCompletion = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=one",
            name: "Store one again"
        )
        let second = try await manager.prepareUnsignedClaim(authUrl: "pubkyauth:///?secret=two", name: "Store two")

        XCTAssertEqual(first.0.accountIndex, 1)
        XCTAssertEqual(retry.0.id, first.0.id)
        XCTAssertEqual(repeatedAfterCompletion.0.accountIndex, 2)
        XCTAssertEqual(second.0.accountIndex, 3)
        XCTAssertEqual(node.exportedAccountIndexes, [1, 2, 3])
        XCTAssertEqual(try WatchOnlyAccountStore.load(defaults: defaults).count, 3)
    }

    @MainActor
    func testEquivalentAuthUrlsReuseTheSamePendingAccount() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)
        let first = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth://signin?caps=/pub/paykit/:rw&secret=same&relay=https%3A%2F%2Frelay.test&x-bitkit-claim=watch-only-account-v1",
            name: "First"
        )
        let reordered = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth://signin?relay=https://relay.test&x-bitkit-claim=watch-only-account-v1&secret=s%61me&caps=/pub/paykit/:rw",
            name: "Renamed"
        )
        let differentRelay = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth://signin?relay=https://other-relay.test&x-bitkit-claim=watch-only-account-v1&secret=same&caps=/pub/paykit/:rw",
            name: "Other relay"
        )

        XCTAssertEqual(reordered.0.id, first.0.id)
        XCTAssertEqual(reordered.0.accountIndex, first.0.accountIndex)
        XCTAssertEqual(differentRelay.0.accountIndex, 2)
        XCTAssertEqual(node.exportedAccountIndexes, [1, 2])
    }

    @MainActor
    func testConcurrentPreparationForTheSameRequestCreatesOneAccount() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        node.creationDelayNanoseconds = 20_000_000
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)

        async let first = manager.prepareUnsignedClaim(authUrl: "pubkyauth://signin?secret=same", name: "Account")
        async let second = manager.prepareUnsignedClaim(authUrl: "pubkyauth://signin?secret=same", name: "Account")
        let prepared = try await (first, second)

        XCTAssertEqual(prepared.0.0.id, prepared.1.0.id)
        XCTAssertEqual(node.exportedAccountIndexes, [1])
        XCTAssertEqual(try WatchOnlyAccountStore.load(defaults: defaults).count, 1)
    }

    func testActivationAndReservationCompletionPersistAtomically() throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let accountIndex = try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "request",
            defaults: defaults
        )
        let record = makeRecord(
            accountIndex: accountIndex,
            xpub: testXpub,
            isTrackingEnabled: false
        )
        try WatchOnlyAccountStore.save([record], defaults: defaults)

        let activeAccounts = try WatchOnlyAccountStore.markSetupActive(id: record.id, defaults: defaults)
        let snapshot = try WatchOnlyAccountStore.backupSnapshot(defaults: defaults)

        XCTAssertEqual(activeAccounts.count, 1)
        XCTAssertEqual(activeAccounts.first?.setupState, .active)
        XCTAssertTrue(try XCTUnwrap(activeAccounts.first).isTrackingEnabled)
        XCTAssertTrue(snapshot.allocationState.pendingAccountIndexByRequest.isEmpty)
        XCTAssertEqual(try WatchOnlyAccountStore.reserveAccountIndex(
            walletIndex: 0,
            requestFingerprint: "request",
            defaults: defaults
        ), 2)
    }

    @MainActor
    func testFailedCreationReservesAndReusesAccountIndex() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        node.failNextCreation = true
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)

        await XCTAssertThrowsErrorAsync {
            try await manager.prepareUnsignedClaim(authUrl: "pubkyauth:///?secret=retry", name: "Retry")
        }
        let retry = try await manager.prepareUnsignedClaim(authUrl: "pubkyauth:///?secret=retry", name: "Retry")
        let next = try await manager.prepareUnsignedClaim(authUrl: "pubkyauth:///?secret=next", name: "Next")

        XCTAssertEqual(retry.0.accountIndex, 1)
        XCTAssertEqual(next.0.accountIndex, 2)
        XCTAssertEqual(node.exportedAccountIndexes, [1, 1, 2])
    }

    @MainActor
    func testTrackingAReusedAccountNeedsItActiveOnThisWallet() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)
        let prepared = try await manager.prepareUnsignedClaim(authUrl: "pubkyauth:///?secret=reuse", name: "Reused")

        func assertMissing(_ id: UUID) async {
            do {
                try await manager.trackReusedAccount(id: id)
                XCTFail("Tracking must fail for an account that is not active on this wallet")
            } catch {
                XCTAssertEqual(error as? WatchOnlyAccountError, .authorizationAccountMissing)
            }
        }

        await assertMissing(prepared.0.id)
        await assertMissing(UUID())
        try await activateSetupAuthorization(manager: manager, id: prepared.0.id)
        node.currentWalletIndex = 1
        await assertMissing(prepared.0.id)
        XCTAssertEqual(node.trackingChanges, [.init(accountIndex: 1, enabled: true)])

        node.currentWalletIndex = 0
        try await manager.trackReusedAccount(id: prepared.0.id)
        XCTAssertEqual(
            node.trackingChanges,
            [.init(accountIndex: 1, enabled: true), .init(accountIndex: 1, enabled: true)]
        )
    }

    @MainActor
    func testRenameTrackingAndActiveStatePersist() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)
        let prepared = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=state",
            name: "Original"
        )

        try await manager.rename(id: prepared.0.id, name: "Creator shop")
        XCTAssertFalse(try XCTUnwrap(try WatchOnlyAccountStore.load(defaults: defaults).first).isTrackingEnabled)
        try await activateSetupAuthorization(manager: manager, id: prepared.0.id)
        try await manager.setTrackingEnabled(id: prepared.0.id, enabled: false)

        let stored = try XCTUnwrap(try WatchOnlyAccountStore.load(defaults: defaults).first)
        XCTAssertEqual(stored.name, "Creator shop")
        XCTAssertFalse(stored.isTrackingEnabled)
        XCTAssertEqual(stored.setupState, .active)
        XCTAssertEqual(node.trackingChanges, [.init(accountIndex: 1, enabled: true), .init(accountIndex: 1, enabled: false)])

        let reloadedManager = WatchOnlyAccountManager(defaults: defaults, node: node)
        try await reloadedManager.setTrackingEnabled(id: stored.id, enabled: true)
        XCTAssertTrue(try XCTUnwrap(try WatchOnlyAccountStore.load(defaults: defaults).first).isTrackingEnabled)
        XCTAssertEqual(
            node.trackingChanges,
            [
                .init(accountIndex: 1, enabled: true),
                .init(accountIndex: 1, enabled: false),
                .init(accountIndex: 1, enabled: true),
            ]
        )
    }

    @MainActor
    func testAuthorizationAndActivationFailWhenPreparedAccountIsMissing() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = WatchOnlyAccountManager(defaults: defaults, node: FakeWatchOnlyAccountNode())
        let missingId = UUID()

        for operation in [
            { (attempt: WatchOnlyAccountAuthorizationAttempt) in try await manager.beginSetupAuthorization(attempt: attempt) },
            { (attempt: WatchOnlyAccountAuthorizationAttempt) in try await manager.markSetupActive(attempt: attempt) },
        ] {
            let attempt = try manager.acquireSetupAuthorizationAttempt(id: missingId)
            do {
                try await operation(attempt)
                XCTFail("Expected a missing authorization account error")
            } catch {
                XCTAssertEqual(error as? WatchOnlyAccountError, .authorizationAccountMissing)
            }
            manager.finishSetupAuthorizationAttempt(attempt)
        }
    }

    @MainActor
    func testFailedAuthorizationUnloadKeepsPersistedAuthorizingState() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)
        let prepared = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=failed-unload",
            name: "Failed unload"
        )
        let authorizationAttempt = try manager.acquireSetupAuthorizationAttempt(id: prepared.0.id)
        defer { manager.finishSetupAuthorizationAttempt(authorizationAttempt) }
        try await manager.beginSetupAuthorization(attempt: authorizationAttempt)
        node.failNextTrackingDisable = true

        await XCTAssertThrowsErrorAsync {
            try await manager.cancelSetupAuthorization(attempt: authorizationAttempt)
        }

        let stored = try XCTUnwrap(try WatchOnlyAccountStore.load(defaults: defaults).first)
        XCTAssertEqual(stored.setupState, .authorizing)
        XCTAssertTrue(stored.isTrackingEnabled)
        XCTAssertEqual(node.trackedAccountIndexes, [prepared.0.accountIndex])
    }

    @MainActor
    func testAuthorizationAttemptRemainsExclusiveAfterCleanupUntilOwnerFinishes() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = WatchOnlyAccountManager(defaults: defaults, node: FakeWatchOnlyAccountNode())
        let prepared = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=exclusive-cleanup",
            name: "Exclusive cleanup"
        )
        let firstAttempt = try manager.acquireSetupAuthorizationAttempt(id: prepared.0.id)
        try await manager.beginSetupAuthorization(attempt: firstAttempt)
        try await manager.cancelSetupAuthorization(attempt: firstAttempt)

        do {
            _ = try manager.acquireSetupAuthorizationAttempt(id: prepared.0.id)
            XCTFail("Expected the original authorization owner to remain exclusive")
        } catch {
            XCTAssertEqual(error as? WatchOnlyAccountError, .authorizationInProgress)
        }

        manager.finishSetupAuthorizationAttempt(firstAttempt)
        let retryAttempt = try manager.acquireSetupAuthorizationAttempt(id: prepared.0.id)
        defer { manager.finishSetupAuthorizationAttempt(retryAttempt) }
        try await manager.beginSetupAuthorization(attempt: retryAttempt)
        manager.finishSetupAuthorizationAttempt(firstAttempt)

        do {
            _ = try manager.acquireSetupAuthorizationAttempt(id: prepared.0.id)
            XCTFail("Expected a stale finish not to release the retry")
        } catch {
            XCTAssertEqual(error as? WatchOnlyAccountError, .authorizationInProgress)
        }
        do {
            try await manager.cancelSetupAuthorization(attempt: firstAttempt)
            XCTFail("Expected stale cleanup to be rejected")
        } catch {
            XCTAssertEqual(error as? WatchOnlyAccountError, .authorizationInProgress)
        }

        let stored = try XCTUnwrap(try WatchOnlyAccountStore.load(defaults: defaults).first)
        XCTAssertEqual(stored.setupState, .authorizing)
        XCTAssertTrue(stored.isTrackingEnabled)
    }

    @MainActor
    func testActivationPersistsAfterCallerCancellationWhileWaitingForLifecycleLock() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let contentionProbe = LifecycleQueueProbe()
        let coordinator = WatchOnlyAccountLifecycleCoordinator {
            contentionProbe.markQueued()
        }
        let lockGate = LifecycleTestGate()
        let lockProbe = LifecycleLockProbe()
        let manager = WatchOnlyAccountManager(
            defaults: defaults,
            lifecycleCoordinator: coordinator,
            node: FakeWatchOnlyAccountNode()
        )
        let prepared = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=cancelled-activation",
            name: "Cancelled activation"
        )
        let authorizationAttempt = try manager.acquireSetupAuthorizationAttempt(id: prepared.0.id)
        defer { manager.finishSetupAuthorizationAttempt(authorizationAttempt) }
        try await manager.beginSetupAuthorization(attempt: authorizationAttempt)
        let lockHolder = Task {
            try await coordinator.withLock {
                await lockProbe.markEntered()
                await lockGate.wait()
            }
        }
        try await waitUntil { await lockProbe.hasEntered }

        let activation = Task { @MainActor in
            try await manager.markSetupActive(attempt: authorizationAttempt)
        }
        try await waitUntil { contentionProbe.queuedCount >= 1 }
        activation.cancel()
        await lockGate.open()
        try await lockHolder.value
        try await activation.value

        let stored = try XCTUnwrap(try WatchOnlyAccountStore.load(defaults: defaults).first)
        XCTAssertEqual(stored.setupState, .active)
        XCTAssertTrue(stored.isTrackingEnabled)
    }

    @MainActor
    func testReconciliationSnapshotWaitsForTheLifecycleLock() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let contentionProbe = LifecycleQueueProbe()
        let coordinator = WatchOnlyAccountLifecycleCoordinator {
            contentionProbe.markQueued()
        }
        let lockGate = LifecycleTestGate()
        let lockProbe = LifecycleLockProbe()
        let manager = WatchOnlyAccountManager(
            defaults: defaults,
            lifecycleCoordinator: coordinator,
            node: FakeWatchOnlyAccountNode()
        )
        let record = makeRecord(accountIndex: 1, xpub: testXpub, setupState: .authorizing)
        let lockHolder = Task {
            try await coordinator.withLock {
                await lockProbe.markEntered()
                await lockGate.wait()
                try WatchOnlyAccountStore.save([record], defaults: defaults)
            }
        }
        try await waitUntil { await lockProbe.hasEntered }

        let snapshot = Task { @MainActor in try await manager.reconciliationSnapshot() }
        try await waitUntil { contentionProbe.queuedCount >= 1 }
        await lockGate.open()
        try await lockHolder.value

        let snapshotIds = try await snapshot.value.accounts.map(\.id)
        XCTAssertEqual(snapshotIds, [record.id])
    }

    @MainActor
    func testAuthorizationSerializesReconciliationUntilTrackingStateIsPersisted() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let contentionProbe = LifecycleQueueProbe()
        let coordinator = WatchOnlyAccountLifecycleCoordinator {
            contentionProbe.markQueued()
        }
        let node = FakeWatchOnlyAccountNode()
        let trackingGate = LifecycleTestGate()
        node.trackingGate = trackingGate
        let manager = WatchOnlyAccountManager(defaults: defaults, lifecycleCoordinator: coordinator, node: node)
        let prepared = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=serialized",
            name: "Serialized"
        )

        let authorizationAttempt = try manager.acquireSetupAuthorizationAttempt(id: prepared.0.id)
        defer { manager.finishSetupAuthorizationAttempt(authorizationAttempt) }
        let authorization = Task { @MainActor in
            try await manager.beginSetupAuthorization(attempt: authorizationAttempt)
        }
        try await waitUntil { await trackingGate.isWaiting }
        let reconciliation = Task { @MainActor in
            try await manager.reconcileTracking()
        }

        try await waitUntil { contentionProbe.queuedCount >= 1 }
        XCTAssertTrue(node.reconciliationSnapshots.isEmpty)
        XCTAssertEqual(node.trackedAccountIndexes, [prepared.0.accountIndex])

        await trackingGate.open()
        try await authorization.value
        try await reconciliation.value

        XCTAssertEqual(node.reconciliationSnapshots.count, 1)
        XCTAssertEqual(node.reconciliationSnapshots.first?.first?.setupState, .authorizing)
        XCTAssertEqual(node.reconciliationSnapshots.first?.first?.isTrackingEnabled, true)
        XCTAssertEqual(node.trackedAccountIndexes, [prepared.0.accountIndex])
        let stored = try XCTUnwrap(try WatchOnlyAccountStore.load(defaults: defaults).first)
        XCTAssertEqual(stored.setupState, .authorizing)
        XCTAssertTrue(stored.isTrackingEnabled)
    }

    @MainActor
    func testCancelledLifecycleWaiterDoesNotEnterCriticalSection() async throws {
        let contentionProbe = LifecycleQueueProbe()
        let coordinator = WatchOnlyAccountLifecycleCoordinator {
            contentionProbe.markQueued()
        }
        let holderGate = LifecycleTestGate()
        let holderProbe = LifecycleLockProbe()
        let waiterProbe = LifecycleLockProbe()
        let followingWaiterProbe = LifecycleLockProbe()

        let holder = Task {
            try await coordinator.withLock {
                await holderProbe.markEntered()
                await holderGate.wait()
            }
        }
        try await waitUntil { await holderProbe.hasEntered }

        let waiter = Task {
            try await coordinator.withLock {
                await waiterProbe.markEntered()
            }
        }
        try await waitUntil { contentionProbe.queuedCount >= 1 }
        waiter.cancel()

        let followingWaiter = Task {
            try await coordinator.withLock {
                await followingWaiterProbe.markEntered()
            }
        }
        try await waitUntil { contentionProbe.queuedCount >= 2 }

        await holderGate.open()
        try await holder.value
        do {
            try await waiter.value
            XCTFail("Expected the cancelled lifecycle waiter to throw")
        } catch is CancellationError {}
        try await followingWaiter.value

        let cancelledWaiterDidEnter = await waiterProbe.hasEntered
        let followingWaiterDidEnter = await followingWaiterProbe.hasEntered
        XCTAssertFalse(cancelledWaiterDidEnter)
        XCTAssertTrue(followingWaiterDidEnter)
    }

    @MainActor
    func testRestorePreservesInFlightAuthorization() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let contentionProbe = LifecycleQueueProbe()
        let coordinator = WatchOnlyAccountLifecycleCoordinator {
            contentionProbe.markQueued()
        }
        let node = FakeWatchOnlyAccountNode()
        let trackingGate = LifecycleTestGate()
        node.trackingGate = trackingGate
        let manager = WatchOnlyAccountManager(defaults: defaults, lifecycleCoordinator: coordinator, node: node)
        let prepared = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=restore-race",
            name: "Original"
        )
        let restored = makeRecord(
            accountIndex: 8,
            xpub: testXpub,
            setupState: .active
        )

        let authorizationAttempt = try manager.acquireSetupAuthorizationAttempt(id: prepared.0.id)
        defer { manager.finishSetupAuthorizationAttempt(authorizationAttempt) }
        let authorization = Task { @MainActor in
            try await manager.beginSetupAuthorization(attempt: authorizationAttempt)
        }
        try await waitUntil { await trackingGate.isWaiting }
        let restore = Task { @MainActor in
            try await manager.restore([restored], allocationState: nil)
        }

        try await waitUntil { contentionProbe.queuedCount >= 1 }
        XCTAssertEqual(try WatchOnlyAccountStore.load(defaults: defaults).first?.id, prepared.0.id)

        await trackingGate.open()
        try await authorization.value
        try await restore.value

        let accounts = try WatchOnlyAccountStore.load(defaults: defaults)
        XCTAssertEqual(Set(accounts.map(\.id)), Set([prepared.0.id, restored.id]))
        let authorizingAccount = try XCTUnwrap(accounts.first(where: { $0.id == prepared.0.id }))
        XCTAssertEqual(authorizingAccount.setupState, .authorizing)
        XCTAssertTrue(authorizingAccount.isTrackingEnabled)
        XCTAssertEqual(manager.accounts, accounts)

        try await manager.markSetupActive(attempt: authorizationAttempt)
        XCTAssertEqual(manager.accounts.first(where: { $0.id == prepared.0.id })?.setupState, .active)
    }

    @MainActor
    func testRestoreUnloadsAccountsMissingFromBackup() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)
        let prepared = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=removed-by-restore",
            name: "Original"
        )
        try await activateSetupAuthorization(manager: manager, id: prepared.0.id)
        let restored = makeRecord(
            accountIndex: 8,
            xpub: testXpub,
            setupState: .active
        )

        try await manager.restore([restored], allocationState: nil)
        try await manager.reconcileTracking()

        XCTAssertEqual(node.trackedAccountIndexes, [restored.accountIndex])
        XCTAssertEqual(node.reconciliationManagedSnapshots.count, 1)
        XCTAssertEqual(Set(node.reconciliationManagedSnapshots[0].map(\.accountIndex)), [prepared.0.accountIndex, restored.accountIndex])
        XCTAssertEqual(try WatchOnlyAccountStore.reconciliationSnapshot(defaults: defaults).managedAccounts, [restored])
    }

    @MainActor
    func testFailedRestoreReconciliationRetainsRemovedAccountsForRetry() async throws {
        let suiteName = "WatchOnlyAccountServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let node = FakeWatchOnlyAccountNode()
        let manager = WatchOnlyAccountManager(defaults: defaults, node: node)
        let prepared = try await manager.prepareUnsignedClaim(
            authUrl: "pubkyauth:///?secret=failed-restore-reconciliation",
            name: "Original"
        )
        try await activateSetupAuthorization(manager: manager, id: prepared.0.id)
        let restored = makeRecord(
            accountIndex: 8,
            xpub: testXpub,
            setupState: .active
        )
        try await manager.restore([restored], allocationState: nil)
        node.failNextReconciliationAfterRemovals = true

        await XCTAssertThrowsErrorAsync {
            try await manager.reconcileTracking()
        }

        XCTAssertTrue(node.trackedAccountIndexes.isEmpty)
        XCTAssertEqual(
            try Set(WatchOnlyAccountStore.reconciliationSnapshot(defaults: defaults).managedAccounts.map(\.accountIndex)),
            [prepared.0.accountIndex, restored.accountIndex]
        )

        try await manager.reconcileTracking()

        XCTAssertEqual(node.trackedAccountIndexes, [restored.accountIndex])
        XCTAssertEqual(try WatchOnlyAccountStore.reconciliationSnapshot(defaults: defaults).managedAccounts, [restored])
    }

    @MainActor
    private func activateSetupAuthorization(manager: WatchOnlyAccountManager, id: UUID) async throws {
        let attempt = try manager.acquireSetupAuthorizationAttempt(id: id)
        defer { manager.finishSetupAuthorizationAttempt(attempt) }
        try await manager.beginSetupAuthorization(attempt: attempt)
        try await manager.markSetupActive(attempt: attempt)
    }

    private func makeRecord(
        accountIndex: UInt32,
        xpub: String,
        walletIndex: Int = 0,
        addressType: String = AddressType.nativeSegwit.stringValue,
        isTrackingEnabled: Bool = true,
        setupState: WatchOnlyAccountSetupState = .pendingDelivery,
        id: UUID = UUID(),
        requestFingerprint: String = "request"
    ) -> WatchOnlyAccountRecord {
        WatchOnlyAccountRecord(
            id: id,
            walletIndex: walletIndex,
            accountIndex: accountIndex,
            addressType: addressType,
            xpub: xpub,
            requestFingerprint: requestFingerprint,
            createdAt: 1000,
            name: "Test",
            isTrackingEnabled: isTrackingEnabled,
            setupState: setupState
        )
    }
}

private struct TrackingChange: Equatable {
    let accountIndex: UInt32
    let enabled: Bool
}

private enum FakeNodeError: Error {
    case creationFailed
    case reconciliationFailed
    case trackingFailed
}

private extension WatchOnlyAccountManager {
    convenience init(
        defaults: UserDefaults, lifecycleCoordinator: WatchOnlyAccountLifecycleCoordinator = .shared, node: FakeWatchOnlyAccountNode
    ) {
        self.init(defaults: defaults, lifecycleCoordinator: lifecycleCoordinator, node: node as WatchOnlyAccountNodeHandling)
        tracker = node
    }
}

private final class FakeWatchOnlyAccountNode: WatchOnlyAccountNodeHandling, WatchOnlyAccountTracker {
    var currentWalletIndex = 0
    var failNextCreation = false
    var failNextReconciliationAfterRemovals = false
    var failNextTrackingDisable = false
    var creationDelayNanoseconds: UInt64 = 0
    var trackingGate: LifecycleTestGate?
    private(set) var exportedAccountIndexes: [UInt32] = []
    private(set) var trackingChanges: [TrackingChange] = []
    private(set) var reconciliationSnapshots: [[WatchOnlyAccountRecord]] = []
    private(set) var reconciliationManagedSnapshots: [[WatchOnlyAccountRecord]] = []
    private(set) var trackedAccountIndexes: Set<UInt32> = []

    func exportWatchOnlyAccountXpub(accountIndex: UInt32, addressType _: AddressType) async throws -> String {
        exportedAccountIndexes.append(accountIndex)
        if creationDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: creationDelayNanoseconds)
        }
        if failNextCreation {
            failNextCreation = false
            throw FakeNodeError.creationFailed
        }
        return accountIndex.isMultiple(of: 2) ? alternateTestXpub : testXpub
    }

    func setWatchOnlyAccountTracking(
        accountIndex: UInt32,
        addressType _: AddressType,
        xpub _: String,
        enabled: Bool
    ) async throws {
        trackingChanges.append(TrackingChange(accountIndex: accountIndex, enabled: enabled))
        if !enabled, failNextTrackingDisable {
            failNextTrackingDisable = false
            throw FakeNodeError.trackingFailed
        }
        if enabled {
            trackedAccountIndexes.insert(accountIndex)
        } else {
            trackedAccountIndexes.remove(accountIndex)
        }
        if let trackingGate {
            await trackingGate.wait()
        }
    }

    func reconcileWatchOnlyAccountTracking(
        records: [WatchOnlyAccountRecord],
        managedRecords: [WatchOnlyAccountRecord]
    ) async throws {
        reconciliationSnapshots.append(records)
        reconciliationManagedSnapshots.append(managedRecords)
        let walletRecords = records.filter { $0.walletIndex == currentWalletIndex }
        let managedAccountIndexes = Set(managedRecords.filter { $0.walletIndex == currentWalletIndex }.map(\.accountIndex))
        let desiredAccountIndexes = Set(walletRecords.filter {
            ($0.setupState == .active || $0.setupState == .authorizing) && $0.isTrackingEnabled
        }.map(\.accountIndex))
        trackedAccountIndexes.subtract(managedAccountIndexes.subtracting(desiredAccountIndexes))
        if failNextReconciliationAfterRemovals {
            failNextReconciliationAfterRemovals = false
            throw FakeNodeError.reconciliationFailed
        }
        trackedAccountIndexes.formUnion(desiredAccountIndexes)
    }
}

private final class LifecycleQueueProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var queuedCount: Int {
        lock.withLock { count }
    }

    func markQueued() {
        lock.withLock { count += 1 }
    }
}

private actor LifecycleLockProbe {
    private(set) var hasAttempted = false
    private(set) var hasEntered = false

    func markAttempted() {
        hasAttempted = true
    }

    func markEntered() {
        hasEntered = true
    }
}

private actor LifecycleTestGate {
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    var isWaiting: Bool {
        waiter != nil
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiter = continuation
        }
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}

private enum LifecycleTestError: Error {
    case timedOut
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @MainActor () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while await !condition() {
        guard clock.now < deadline else { throw LifecycleTestError.timedOut }
        await Task.yield()
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> some Any,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {}
}
