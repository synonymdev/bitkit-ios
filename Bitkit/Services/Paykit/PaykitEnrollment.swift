import Foundation
import Paykit

/// The enrollment calls of Paykit's `WalletEnrollment` and `WalletHost`, so the resume logic can run against fakes.
protocol PaykitEnrollmentSteps {
    associatedtype Wallet

    func begin(reference: Data) async throws -> EnrollmentInfo
    func prepare(reference: Data, clientId: String, clientKey: Data, capabilities: String, authSecret: Data) async throws -> EnrollmentRequest
    func approveOwn(
        identitySecret: Data,
        dispatchOrigin: String,
        signedRequest: Data,
        clientId: String,
        clientKey: Data,
        capabilities: String,
        authSecret: Data
    ) async throws -> SelfEnrollmentApproval
    /// Carries on as the signer `signerId` names and returns the ID to keep from then on.
    func restoreOwnSigner(identitySecret: Data, signerId: Data) async throws -> Data
    func accept(reference: Data, identity: Data, claim: Data) async throws
    func complete(reference: Data) async throws -> Wallet
    func load(appId: Data) async throws -> Wallet
    /// Installs the app a backup is of in the empty store.
    func restore(appId: Data, bytes: Data) async throws -> Wallet
    /// Reads the feed: whether the identity no longer has the wallet's app, or nil while more waits to be read. It counts
    /// too when an earlier read brought it.
    func readsRemoval(_ wallet: Wallet) async throws -> Bool?
    func close(_ wallet: Wallet) async
}

struct PaykitSdkEnrollmentSteps: PaykitEnrollmentSteps {
    let enrollment: WalletEnrollment
    let host: WalletHost

    /// Every scope the Paykit flows use, asked for at the first enrollment: a different set enrolls anew and drops the
    /// store, so no later flow adds one. No extensions, so `paykit_prune` is never requested.
    static let scopes = WalletScopes(
        pay: true, request: true, allowance: true, allowanceExecute: true, contacts: true, manageContacts: true, recovery: true
    )

    func begin(reference: Data) async throws -> EnrollmentInfo {
        try await enrollment.beginEnrollment(reference: reference)
    }

    func prepare(reference: Data, clientId: String, clientKey: Data, capabilities: String, authSecret: Data) async throws -> EnrollmentRequest {
        try await enrollment.prepareEnrollment(
            reference: reference, clientId: clientId, clientKey: clientKey, capabilities: capabilities, authSecret: authSecret,
            scopes: Self.scopes
        )
    }

    func approveOwn(
        identitySecret: Data,
        dispatchOrigin: String,
        signedRequest: Data,
        clientId: String,
        clientKey: Data,
        capabilities: String,
        authSecret: Data
    ) async throws -> SelfEnrollmentApproval {
        try await host.approveOwnEnrollment(
            identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, signedRequest: signedRequest, clientId: clientId,
            clientKey: clientKey, capabilities: capabilities, authSecret: authSecret
        )
    }

    func restoreOwnSigner(identitySecret: Data, signerId: Data) async throws -> Data {
        try await host.restoreOwnSigner(identitySecret: identitySecret, signerId: signerId)
    }

    func accept(reference: Data, identity: Data, claim: Data) async throws {
        try await enrollment.acceptApproval(reference: reference, identity: identity, claim: claim)
    }

    func complete(reference: Data) async throws -> NativeWallet {
        try await host.completeEnrollment(reference: reference)
    }

    func load(appId: Data) async throws -> NativeWallet {
        try await host.load(appId: appId)
    }

    func restore(appId: Data, bytes: Data) async throws -> NativeWallet {
        try await host.restore(appId: appId, bytes: bytes)
    }

    func readsRemoval(_ wallet: NativeWallet) async throws -> Bool? {
        try await Self.readsRemoval(kept: wallet.unacknowledgedEvents, read: wallet.readFeed)
    }

    /// Paykit reports a removal only once, and keeps it in `kept` from then on.
    static func readsRemoval(kept: () async throws -> [WalletEvent], read: () async throws -> WalletReceiveReport) async throws -> Bool? {
        do {
            if try await kept().contains(where: { isRemoval($0.data) }) {
                return true
            }
            for _ in 0 ..< PaykitWalletWake.maxReceives {
                let report = try await read()
                if report.events.contains(where: { Self.isRemoval($0.data) }) {
                    return true
                }
                if report.stopped || !report.more {
                    return false
                }
            }
            return nil
        } catch let WalletError.Recovery(failure) where failure.dispatchRefusal()?.kind() == .left {
            return true
        }
    }

    /// An account that is gone isn't one: its provider was lost, and the app goes on at the next one.
    static func isRemoval(_ data: WalletEventData) -> Bool {
        switch data {
        case .account(event: .removed), .account(event: .left): true
        default: false
        }
    }

    func close(_ wallet: NativeWallet) async {
        do {
            try await wallet.shutdown()
        } catch {
            Logger.warn("Paykit wallet shutdown failed: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
        }
    }
}

/// Self-enrollment with the user's identity key (Paykit FFI README, "Enroll with the user's identity key"). Every step is
/// idempotent for the same reference and auth values, so a kill at any step resumes by running the steps again.
struct PaykitEnrollmentFlow<Steps: PaykitEnrollmentSteps> {
    let steps: Steps
    let stateStore: PaykitEnrollmentStateStore
    let signerIds: PaykitSignerIdStore
    let clientId: String
    let identity: String
    var scopes = PaykitSdkEnrollmentSteps.scopes.recordKey
    var random: (Int) throws -> Data = PaykitEnrollmentState.secureRandom

    /// Opens the app this device enrolled before, or enrolls it. Only an enrollment can take over signing, so of two
    /// devices with the same identity the one set up last signs, and the other never takes that back when it opens.
    func open(
        identitySecret: Data, dispatchOrigin: String, restoringSigner: (() async throws -> Data) async throws -> Data
    ) async throws -> Steps.Wallet {
        if let appId = try savedState()?.appId {
            return try await steps.load(appId: appId)
        }
        return try await enroll(identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, restoringSigner: restoringSigner)
    }

    private func savedState() throws -> PaykitEnrollmentState? {
        try stateStore.load().flatMap { $0.matches(identity: identity, scopes: scopes) ? $0 : nil }
    }

    /// Restores the signer here when this installation no longer has it, after a reinstall or on a restored wallet, by the
    /// signer ID the wallet's backup kept. Without one nothing tells that this wallet signed before, so it takes nothing over
    /// by itself. `restoringSigner` runs the restore, or throws when none may run.
    private func enroll(
        identitySecret: Data, dispatchOrigin: String, restoringSigner: (() async throws -> Data) async throws -> Data
    ) async throws -> Steps.Wallet {
        let saved = try savedState()
        var state = try saved ?? PaykitEnrollmentState.fresh(identity: identity, scopes: scopes, random: random)
        try stateStore.save(state)

        let info = try await steps.begin(reference: state.reference)
        let capabilities = info.appRecordPath + ":rw"
        let (clientKey, authSecret) = (state.clientKey, state.authSecret)
        let request = try await steps.prepare(
            reference: state.reference, clientId: clientId, clientKey: clientKey, capabilities: capabilities, authSecret: authSecret
        )
        let approve = {
            try await steps.approveOwn(
                identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, signedRequest: request.signedRequest,
                clientId: clientId, clientKey: clientKey, capabilities: capabilities, authSecret: authSecret
            )
        }
        let approval: SelfEnrollmentApproval
        do {
            approval = try await approve()
        } catch WalletError.SignerRestoreRequired {
            guard let signerId = try signerIds.load() else { throw WalletError.SignerRestoreRequired }
            try await signerIds.save(restoringSigner { try await steps.restoreOwnSigner(identitySecret: identitySecret, signerId: signerId) })
            do {
                approval = try await approve()
            } catch WalletError.SignerRestoreRequired {
                throw PaykitSignerRestoreUsed()
            }
        }
        try signerIds.save(approval.signerId)
        try await steps.accept(reference: state.reference, identity: approval.identity, claim: approval.claim)
        let wallet = try await steps.complete(reference: state.reference)
        state.appId = info.appId
        try await save(state, opened: wallet)
        return wallet
    }

    private func save(_ state: PaykitEnrollmentState, opened wallet: Steps.Wallet) async throws {
        do {
            try stateStore.save(state)
        } catch {
            // The caller only closes a wallet it gets back, so one that never reaches it shuts down here.
            await steps.close(wallet)
            throw error
        }
    }

    // MARK: - Restore

    /// Opens the app `backup` is of, or answers nil when Paykit refuses the backup, which leaves the store empty. Its marker
    /// is saved before anything reads the feed: that read can register a new receive key, which restoring the same bytes
    /// once more would lose.
    func restore(_ backup: PaykitStoreBackup.Store) async throws -> Steps.Wallet? {
        var state = try PaykitEnrollmentState.fresh(identity: identity, scopes: scopes, random: random)
        state.appId = backup.appId.hexaData
        state.isRestoring = true
        state.restoredSignerId = try signerIds.load()
        let wallet: Steps.Wallet
        do {
            wallet = try await steps.restore(appId: backup.appId.hexaData, bytes: backup.data)
        } catch let error where Self.isRefusal(ofBackup: error) {
            Logger.warn("Paykit's backup not restored: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
            return nil
        }
        try await save(state, opened: wallet)
        return wallet
    }

    /// Paykit checks a backup before it writes any of it, so every refusal is of the backup itself. A store that failed isn't one.
    private static func isRefusal(ofBackup error: Error) -> Bool {
        switch error as? WalletError {
        case .InvalidInput, .NotSent, .Permanent, .Recovery: true
        case let .OutcomeUnknown(failure): failure.code() == "invalid_data"
        default: false
        }
    }

    func isRestoring() throws -> Bool {
        try savedState()?.isRestoring ?? false
    }

    /// Signs from this installation on, with the signer ID the wallet's backup had when the restore began, and ends the
    /// restore. Without `identitySecret`, as for an identity Pubky Ring signs for, or without that ID there is no signer to
    /// bring back, nor once another installation signs.
    func finishRestore(identitySecret: Data?, restoringSigner: (() async throws -> Data) async throws -> Data) async throws {
        guard var state = try savedState() else { return }
        if let identitySecret, let signerId = state.restoredSignerId {
            do {
                try await signerIds.save(restoringSigner { try await steps.restoreOwnSigner(identitySecret: identitySecret, signerId: signerId) })
            } catch WalletError.NotSigner {
                Logger.info("Another installation signs for the restored Paykit identity", context: "PaykitWalletService")
            }
        }
        state.isRestoring = nil
        state.restoredSignerId = nil
        try stateStore.save(state)
    }
}

/// Opens an identity's wallet: the one on this device, else the one the wallet backup keeps, else a new one.
struct PaykitWalletOpening<Steps: PaykitEnrollmentSteps> {
    struct Opened {
        let wallet: Steps.Wallet
        /// Set for a restored wallet that read its feed: what is left of the restore, see `PaykitEnrollmentFlow.finishRestore`.
        let unfinished: PaykitEnrollmentFlow<Steps>?
    }

    /// Over the store on this device, which `removeStore` replaced with an empty one.
    let flow: () throws -> PaykitEnrollmentFlow<Steps>
    /// The backup to restore, if this device has no wallet of the identity. Throws when it can't be read now, and then
    /// nothing opens: a new wallet in its place would lose what it holds.
    let backup: () async throws -> PaykitStoreBackup.Store?
    /// Deletes the store and its marker.
    let removeStore: () throws -> Void

    func open(
        identitySecret: Data, dispatchOrigin: String, restoringSigner: (() async throws -> Data) async throws -> Data
    ) async throws -> Opened {
        let flow = try flow()
        var restored: Steps.Wallet?
        if let backup = try await backup() {
            restored = try await flow.restore(backup)
        }
        let wallet = if let restored {
            restored
        } else {
            try await flow.open(identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, restoringSigner: restoringSigner)
        }
        do {
            guard try restored != nil || flow.isRestoring() else { return Opened(wallet: wallet, unfinished: nil) }
        } catch {
            // The caller never gets this wallet, so it shuts down here.
            await flow.steps.close(wallet)
            throw error
        }
        do {
            switch try await flow.steps.readsRemoval(wallet) {
            case false?: return Opened(wallet: wallet, unfinished: flow)
            case nil: return Opened(wallet: wallet, unfinished: nil)
            case true?: break
            }
        } catch {
            // The feed reads again, and the next opening tries what is left of the restore.
            Logger.warn("A restored Paykit wallet's first read failed: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
            return Opened(wallet: wallet, unfinished: nil)
        }
        Logger.warn("The restored Paykit app was removed from its identity, enrolling a new one", context: "PaykitWalletService")
        await flow.steps.close(wallet)
        try removeStore()
        let new = try await self.flow()
            .open(identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, restoringSigner: restoringSigner)
        return Opened(wallet: new, unfinished: nil)
    }
}

extension WalletScopes {
    /// Every scope, in a fixed order, so an enrollment marker can tell whether it asked for the scopes this build asks for.
    var recordKey: String {
        var parts: [String] = []
        let flags = [
            ("pay", pay), ("request", request), ("allowance", allowance), ("allowanceExecute", allowanceExecute),
            ("contacts", contacts), ("manageContacts", manageContacts), ("recovery", recovery), ("swap", swap),
        ]
        parts += flags.compactMap { $0.1 ? $0.0 : nil }
        parts += requestLabels.map { "request_label:\($0)" }
        parts += extensions.map { "extension:\($0)" }
        return parts.joined(separator: ",")
    }
}
