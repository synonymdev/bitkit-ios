import BitkitCore
import Foundation
import Paykit
import UIKit

/// The wallet of a pubky Pubky Ring manages. Bitkit opens it only with what Ring approved, and never enrolls it itself.
enum PaykitRingWallet {
    /// Where a sign-in enrolls. The wallet's own store stays as it is until Ring's approval is in, so a sign-in the user
    /// cancels loses nothing.
    static var pendingStorage: URL {
        Env.paykitStorage.deletingLastPathComponent().appendingPathComponent("paykit-ring")
    }

    /// The store a sign-in enrolled in is gone, so there is nothing to install.
    struct StoreMissing: Error {}

    /// The enrollment to open for `pubky`, or nil when Ring didn't approve this installation for it. It has no session of Ring's
    /// once a sign-out ended that.
    static func enrollment(
        of pubky: String,
        marker: PaykitEnrollmentState?,
        databaseExists: Bool,
        scopes: String = PaykitSdkEnrollmentSteps.scopes.recordKey
    ) -> (appId: Data, session: String?)? {
        guard let marker, databaseExists, PubkyPublicKeyFormat.matches(marker.identity, pubky), marker.scopes == scopes,
              let appId = marker.appId, marker.isRingApproved
        else { return nil }
        return (appId, marker.ringSession)
    }

    /// Opens the wallet of `pubky`, linked as `adopted`.
    static func open(
        pubky: String, adopted: (sourceApp: String, pubky: String)?, attempt: PaykitOpenAttempt,
        marker: () throws -> PaykitEnrollmentState? = { try KeychainPaykitEnrollmentStateStore().load() },
        databaseExists: () -> Bool = { FileManager.default.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path) },
        heldKey: ((sourceApp: String, pubky: String)?) -> String? = { PaykitWalletService.heldSecretKeyHex(adopted: $0) }
    ) async throws -> (store: PaykitWalletStore, method: PaykitWalletPaymentMethod, host: WalletHost, wallet: NativeWallet)? {
        guard let enrollment = try enrollment(of: pubky, marker: marker(), databaseExists: databaseExists()) else { return nil }
        let homeserver: PaykitHomeserver
        if let session = enrollment.session {
            try await PubkySessionService.shared.configureClient()
            homeserver = Self.homeserver(pubky: pubky, session: session)
        } else {
            guard let secretKeyHex = heldKey(adopted) else { return nil }
            try await PaykitWalletService.askForSession(secretKeyHex: secretKeyHex)
            homeserver = .app(of: attempt)
        }
        try attempt.check()
        let store = try PaykitUnreadableStore.store(in: Env.paykitStorage)
        let method = PaykitWalletService.paymentMethod { attempt.isCurrent }
        let host = try PaykitWalletService.walletHost(store: store, homeserver: homeserver, method: method)
        do {
            return try await (store, method, host, PaykitUnreadableStore.opening { try await host.load(appId: enrollment.appId) })
        } catch let unreadable as PaykitUnreadableStore.Unreadable {
            // So the next try gets the store at once.
            store.revoke()
            throw unreadable
        }
    }

    /// Writes with the session Ring granted, and only for its own pubky.
    fileprivate static func homeserver(pubky: String, session: String) -> PaykitHomeserver {
        PaykitHomeserver(sessionSecret: { PubkyPublicKeyFormat.matches($0, pubky) ? session : nil })
    }

    /// Ends a session Ring granted on the server.
    static func revoke(_ session: String) async throws {
        try await PubkySessionService.shared.configureClient()
        try await pubkyRevokeGrantSession(sessionSecret: session, clientId: PubkySessionService.clientID)
    }

    /// Whether a sign-in with `pubky` may replace the wallet's store: only that of the same identity, or of none. A pubky made in
    /// Bitkit takes one only while Ring shares it.
    static func mayTakeWallet(
        for pubky: String,
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        hasStoredIdentity: () throws -> Bool = { try PubkyProfileManager.hasStoredIdentity() },
        // A no ends a saved sign-in, so records of Ring's that can't be read throw rather than count as not shared.
        isSharedByRing: (String) throws -> Bool = { pubky in
            // As does what Bitkit noted of who signs, which `isSharedByRing` takes for no when it can't be read.
            _ = try PaykitSessionRefusal.knownRefusal(of: pubky)
            var failure: Error?
            let isShared = PubkyProfileManager.isSharedByRing(publicKey: pubky, ringPubkys: {
                do {
                    return try SharedPubkyKeychain.readRingIdentities()
                } catch {
                    failure = error
                    return []
                }
            })
            if let failure {
                throw failure
            }
            return isShared
        }
    ) throws -> Bool {
        if let adopted {
            return PubkyPublicKeyFormat.matches(adopted.pubky, pubky)
        }
        return try !hasStoredIdentity() || isSharedByRing(pubky)
    }

    /// Whether the wallet's store is the one `state` enrolled: its marker is saved and its own store has moved in.
    static func isInstalled(
        _ state: PaykitRingSignInState,
        session: String,
        marker: PaykitEnrollmentState?,
        pending: URL = pendingStorage,
        storage: URL = Env.paykitStorage,
        fileManager: FileManager = .default
    ) -> Bool {
        let databaseExists = fileManager.fileExists(atPath: PaykitWalletStore.databaseUrl(in: storage).path)
        guard !fileManager.fileExists(atPath: pending.path),
              let installed = enrollment(of: state.pubky, marker: marker, databaseExists: databaseExists)
        else { return false }
        return installed == (state.appId, session)
    }

    /// Replaces the wallet's store with the one at `pending`, and with it the contacts' payment lists, which the new one never
    /// published.
    static func adoptStore(
        from pending: URL, to storage: URL, lists: PaykitContactListFile = .live, fileManager: FileManager = .default,
        storeRemoved: () -> Void = PaykitWalletService.storeRemoved
    ) throws {
        guard fileManager.fileExists(atPath: pending.path) else { throw StoreMissing() }
        if fileManager.fileExists(atPath: storage.path) {
            try fileManager.removeItem(at: storage)
        }
        // Also when the old store was set aside already.
        storeRemoved()
        lists.removed()
        try fileManager.moveItem(at: pending, to: storage)
    }

    /// Moves in the store the app of the marker still waits for, whether or not its sign-in is still saved. Where that fails, the store and
    /// the marker stay as they are.
    static func bringStore() throws {
        let marker = KeychainPaykitEnrollmentStateStore()
        try marker.changing {
            guard var state = try marker.load(), state.awaitsStore == true else { return }
            // It is gone where Bitkit was closed right after the move.
            if FileManager.default.fileExists(atPath: pendingStorage.path) {
                try adoptStore(from: pendingStorage, to: Env.paykitStorage)
            }
            state.awaitsStore = nil
            try marker.save(state)
        }
    }
}

extension PaykitRingSignInCalls {
    static func live(closeWallet: @escaping (_ then: @escaping @Sendable () throws -> Void) async throws -> Void) -> Self {
        func enrollment() throws -> WalletEnrollment {
            try WalletEnrollment(store: PaykitWalletStore(directory: PaykitRingWallet.pendingStorage))
        }
        return Self(
            begin: { reference in
                guard Env.paykitDispatchOrigin != nil else { throw WalletError.InvalidInput(field: "dispatch origin") }
                let info = try await enrollment().beginEnrollment(reference: reference, scopes: PaykitSdkEnrollmentSteps.scopes)
                return (info.appId, info.capabilities)
            },
            prepare: { reference, grant in
                try await enrollment().prepareEnrollment(
                    reference: reference, clientId: grant.clientId, clientKey: grant.clientKey, capabilities: grant.capabilities,
                    authSecret: grant.authSecret, scopes: PaykitSdkEnrollmentSteps.scopes
                ).signedRequest
            },
            accept: { reference, pubky, claim in
                try await enrollment().acceptApproval(reference: reference, identity: pubkyPublicKeyToBytes(value: pubky), claim: claim)
            },
            mayTakeWallet: { try PaykitRingWallet.mayTakeWallet(for: $0) },
            isStanding: { try await PubkySessionService.shared.isRingSessionStanding($0, appId: $1) },
            keepEnd: { try await PaykitWalletService.keepEndedApproval(for: $0) },
            isInstalled: { try PaykitRingWallet.isInstalled($0, session: $1, marker: KeychainPaykitEnrollmentStateStore().load()) },
            install: { state, session in
                let pending = PaykitRingWallet.pendingStorage
                guard FileManager.default.fileExists(atPath: pending.path) else { throw PaykitRingWallet.StoreMissing() }
                try await PubkySessionService.shared.configureClient()
                // It only enrolls, so it pays nothing.
                let wallet = try await PaykitWalletService.walletHost(
                    store: PaykitWalletStore(directory: pending),
                    homeserver: PaykitRingWallet.homeserver(pubky: state.pubky, session: session),
                    method: PaykitWalletService.paymentMethod { false }
                ).completeEnrollment(reference: state.reference)
                try await wallet.shutdown()
            },
            closeWallet: closeWallet,
            adoptStore: { try PaykitRingWallet.bringStore() },
            discardStore: {
                try KeychainPaykitEnrollmentStateStore().changing {
                    try PaykitRingWallet.bringStore()
                    try? FileManager.default.removeItem(at: PaykitRingWallet.pendingStorage)
                }
            },
            startGrant: { capabilities, clientSecretKey, authSecret in
                try await PubkySessionService.shared.configureClient()
                return try await pubkyStartGrantAuth(
                    capabilities: capabilities, clientId: PubkySessionService.clientID, clientSecretKey: clientSecretKey, authSecret: authSecret
                )
            },
            awaitGrant: { try await pubkyAwaitGrantAuth(requestId: $0, timeoutSecs: $1) },
            cancelGrant: { _ = await pubkyCancelGrantAuth(requestId: $0) },
            revoke: PaykitRingWallet.revoke,
            link: { try dispatchAuthUrl(grantUrl: $0, signedRequest: $1, dispatchOrigin: Env.paykitDispatchOrigin) },
            awaitApproval: { try await dispatchAwaitApproval(authUrl: $0, timeoutSecs: $1) },
            acknowledge: { try await dispatchAckApproval(authUrl: $0, receipt: $1) },
            openRing: { url in await UIApplication.shared.open(url) },
            loadState: { try Keychain.load(key: .paykitRingSignIn).map { try JSONDecoder().decode(PaykitRingSignInState.self, from: $0) } },
            saveState: { try Keychain.upsert(key: .paykitRingSignIn, data: JSONEncoder().encode($0)) },
            deleteState: { try Keychain.delete(key: .paykitRingSignIn) },
            saveEnrollment: { next in
                let marker = KeychainPaykitEnrollmentStateStore()
                var givenUpSession: String?
                try marker.changing {
                    let old = try marker.load()
                    let isNextIdentity = !PubkyPublicKeyFormat.matches(old?.identity, next.identity)
                    // Read before anything moves: where it can't be, the approval stays and is tried again.
                    let ownKey = try Keychain.loadString(key: .pubkySecretKey)
                    let isOwn = PubkyProfileManager.isOwnPubky(next.identity, storedKey: { ownKey })
                    let ownIdentity = isOwn ? next.identity : nil
                    let isRefused = try ownIdentity.map { try PaykitSessionRefusal.knownRefusal(of: $0, store: marker) } == true
                    // It names the new app already where Bitkit was closed before the new store moved in. Ring may have removed that since.
                    if old?.reference == next.reference {
                        guard old?.isRemoved != true else { throw PaykitRingRemoval.RemovedByRing() }
                    } else {
                        if let old {
                            PaykitWalletService.keepSentRequests(of: old, replacedBy: next)
                        }
                        // The store `adoptStore` replaces next holds the records of whoever the marker still names.
                        PaykitWalletService.keepBackedUpRecords()
                        try PaykitRingRemoval.setStoreAside(of: old, for: (next.identity, PaykitRingWallet.pendingStorage))
                        // Before the marker names the new app: that the homeserver ended this session would say nothing about that one.
                        // Bitkit's own pubky keeps it until the renewed one took its place, which revokes it.
                        if !isOwn {
                            try Keychain.delete(key: .paykitSession)
                        }
                    }
                    // For Bitkit's own pubky: Ring signs for the app it approved, until Paykit answers that this phone does.
                    var next = next
                    if isOwn {
                        next.keepWhatIsKnown(ofPubkyIn: old)
                        next.isSignedElsewhere = true
                        // This is the new approval.
                        if isRefused {
                            next.isSessionRefused = true
                        }
                        next.isApprovedSinceRefusal = next.isSessionRefused
                    }
                    try marker.save(next)
                    if isOwn {
                        PaykitRingNote.forget(\.isSessionRefused)
                    }
                    if isNextIdentity {
                        PaykitAutomaticPayments.shared.forgetRemovals()
                    }
                    // The marker no longer carries it, so nothing else would end it.
                    if old?.reference != next.reference, old?.ringSession != next.ringSession {
                        givenUpSession = old?.ringSession
                    }
                }
                PaykitWalletService.endGivenUpSession(givenUpSession)
            }
        )
    }
}
