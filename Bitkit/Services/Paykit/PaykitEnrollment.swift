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
    /// Carries on as the signer `signerId` names, and answers with the ID to keep from then on.
    func restoreOwnSigner(identitySecret: Data, signerId: Data) async throws -> LocalSigner
    /// Finds, without changing anything, the loss by which the account starts again where the signer on this phone can't go on.
    func surveyAccountStart(identitySecret: Data, signerId: Data, dispatchOrigin: String) async throws -> AccountStart
    /// Starts the identity's account again at the server that lost it, and carries on as the signer `signerId` names. Without one it
    /// takes signing over from whoever has it, which only the user asks for.
    func startAccountAgain(identitySecret: Data, signerId: Data?, dispatchOrigin: String, loss: AccountLoss?) async throws -> LocalSigner
    func accept(reference: Data, identity: Data, claim: Data) async throws
    func complete(reference: Data) async throws -> Wallet
    func load(appId: Data) async throws -> Wallet
    /// Installs the app a backup is of in the empty store.
    func restore(appId: Data, bytes: Data) async throws -> Wallet
    /// Reads the feed to its end, and tells whether the identity still has the wallet's app.
    func readFeed(_ wallet: Wallet) async throws -> PaykitRestoredFeed
    /// The signer's own work, which takes an app that left off the identity's list.
    func runSigner(identitySecret: Data) async throws -> ResumedAppApprovals
    func close(_ wallet: Wallet) async
}

/// What the feed of a restored app tells about it.
enum PaykitRestoredFeed {
    case current
    /// The identity's signer removed it.
    case removed
    /// It left its identity for good.
    case left
    /// Nothing more comes, which an app that left reads too until the identity's signer took it off the list.
    case stopped
    /// More waits to be read.
    case unread
}

struct PaykitSdkEnrollmentSteps: PaykitEnrollmentSteps {
    let enrollment: WalletEnrollment
    let host: WalletHost

    /// Every scope the Paykit flows use, asked for at the first enrollment: a different set enrolls anew and drops the
    /// store, so no later flow adds one.
    static let scopes = WalletScopes(
        pay: true, request: true, allowance: true, allowanceExecute: true, contacts: true, manageContacts: true, recovery: true
    )

    func begin(reference: Data) async throws -> EnrollmentInfo {
        try await enrollment.beginEnrollment(reference: reference, scopes: Self.scopes)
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

    func restoreOwnSigner(identitySecret: Data, signerId: Data) async throws -> LocalSigner {
        try await host.restoreOwnSigner(identitySecret: identitySecret, signerId: signerId)
    }

    func surveyAccountStart(identitySecret: Data, signerId: Data, dispatchOrigin: String) async throws -> AccountStart {
        try await host.surveyAccountStart(identitySecret: identitySecret, signerId: signerId, dispatchOrigin: dispatchOrigin)
    }

    func startAccountAgain(identitySecret: Data, signerId: Data?, dispatchOrigin: String, loss: AccountLoss?) async throws -> LocalSigner {
        try await host.startAccountAgain(identitySecret: identitySecret, signerId: signerId, dispatchOrigin: dispatchOrigin, loss: loss)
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

    func readFeed(_ wallet: NativeWallet) async throws -> PaykitRestoredFeed {
        do {
            for _ in 0 ..< PaykitWalletWake.maxReceives {
                let report = try await wallet.readFeed()
                if report.stopped {
                    return .stopped
                }
                if !report.more {
                    return .current
                }
            }
            return .unread
        } catch where Self.hasEnded(error) {
            return Self.hasLeft(error) ? .left : .removed
        }
    }

    func runSigner(identitySecret: Data) async throws -> ResumedAppApprovals {
        let grants = PaykitGrantApprover(secretKeyHex: identitySecret.hex, approve: PaykitGrantApprover.approveWithCore)
        return try await host.resumeAppApprovals(identitySecret: identitySecret, grants: grants)
    }

    /// Whether `error` tells that the app is no longer one of its identity: its signer removed it, or it left by itself.
    static func hasEnded(_ error: Error) -> Bool {
        hasLeft(error) || PaykitWalletService.isRemoved(error)
    }

    /// Whether `error` tells that the app left its identity, as at a profile deletion.
    static func hasLeft(_ error: Error) -> Bool {
        guard case let WalletError.Recovery(failure) = error else { return false }
        return failure.code() == "left"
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
    let dispatchOrigin: String
    var scopes = PaykitSdkEnrollmentSteps.scopes.recordKey
    var random: (Int) throws -> Data = PaykitEnrollmentState.secureRandom
    /// Throws once this wallet or its sign-in has ended, so that no start of the account is made for it any more.
    var checkStillWanted: () throws -> Void = {}
    /// Told of a backup whose app this phone goes on with.
    var onRestored: (PaykitStoreBackup.Store) -> Void = { _ in }
    /// Set while the user's tap has Bitkit sign for the identity again: an enrollment takes over right before its own approval.
    var takeOver: PaykitSigningTakeOver?

    /// Opens the app this device enrolled before, or enrolls it. Only an enrollment can take over signing, so of two
    /// devices with the same identity the one set up last signs, and the other never takes that back when it opens.
    func open(identitySecret: Data, restoringSigner: (() async throws -> Data) async throws -> Data) async throws -> Steps.Wallet {
        if let appId = try savedState()?.appId {
            return try await PaykitUnreadableStore.opening { try await steps.load(appId: appId) }
        }
        return try await enroll(identitySecret: identitySecret, restoringSigner: restoringSigner)
    }

    private func savedState() throws -> PaykitEnrollmentState? {
        try stateStore.load().flatMap { $0.matches(identity: identity, scopes: scopes) ? $0 : nil }
    }

    /// Restores the signer here when this installation no longer has it, after a reinstall or on a restored wallet, by the
    /// signer ID the wallet's backup kept. Without one nothing tells that this wallet signed before, so it takes nothing over
    /// by itself. `restoringSigner` runs the restore, or throws when none may run.
    private func enroll(
        identitySecret: Data, restoringSigner: (() async throws -> Data) async throws -> Data
    ) async throws -> Steps.Wallet {
        var state = try stateStore.changing {
            var current: PaykitEnrollmentState
            if let saved = try savedState() {
                current = saved
            } else {
                current = try PaykitEnrollmentState.fresh(identity: identity, scopes: scopes, random: random)
                try current.keepWhatIsKnown(ofPubkyIn: stateStore.load())
            }
            try stateStore.save(current)
            return current
        }

        let info = try await steps.begin(reference: state.reference)
        let capabilities = info.capabilities
        let (clientKey, authSecret) = (state.clientKey, state.authSecret)
        let request: EnrollmentRequest
        do {
            request = try await steps.prepare(
                reference: state.reference, clientId: clientId, clientKey: clientKey, capabilities: capabilities, authSecret: authSecret
            )
        } catch WalletError.EnrollmentUnavailable {
            // The app joined, but its opening ended before the marker said so. Completing it once more opens the same app.
            return try await complete(state, appId: info.appId)
        }
        if let takeOver {
            try await takeOver.once { try await takeOverSigning(identitySecret: identitySecret) }
            // What it changed in the marker stays.
            state = try savedState() ?? state
        }
        let approveOnce = {
            try await steps.approveOwn(
                identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, signedRequest: request.signedRequest,
                clientId: clientId, clientKey: clientKey, capabilities: capabilities, authSecret: authSecret
            )
        }
        let approve = {
            do {
                return try await approveOnce()
            } catch where PaykitWalletService.isStartUnfinished(error) {
                // Without the ID it signed by, Paykit would take signing over from another installation, which only the user may ask for.
                guard let signerId = try signerIds.load() else { throw error }
                try await signerIds.save(finishAccountStart(identitySecret: identitySecret, signerId: signerId).signerId)
                return try await approveOnce()
            }
        }
        let approval: SelfEnrollmentApproval
        do {
            approval = try await approve()
        } catch WalletError.SignerRestoreRequired {
            guard let signerId = try signerIds.load() else { throw WalletError.SignerRestoreRequired }
            _ = try await restoreSigner(signerId, identitySecret: identitySecret, restoringSigner: restoringSigner)
            do {
                approval = try await approve()
            } catch WalletError.SignerRestoreRequired {
                throw PaykitSignerRestoreUsed()
            }
        }
        try signerIds.save(approval.signerId)
        try await steps.accept(reference: state.reference, identity: approval.identity, claim: approval.claim)
        return try await complete(state, appId: info.appId)
    }

    private func complete(_ state: PaykitEnrollmentState, appId: Data) async throws -> Steps.Wallet {
        let wallet = try await steps.complete(reference: state.reference)
        var state = state
        state.appId = appId
        state.replaced = nil
        state.isSignedElsewhere = nil
        state.awaitsFirstRead = true
        state.awaitsReconciliation = true
        do {
            try stateStore.save(state)
        } catch is CancellationError {
            // The opening ended meanwhile. The app is on the identity's list by now, so the caller gets its wallet, for the last
            // calls and the close.
        } catch {
            await steps.close(wallet)
            throw error
        }
        return wallet
    }

    /// Has this installation sign for the identity in the place of the one that does, and keeps the ID it signs by from then on.
    /// Where the account is gone for good, it starts again with that. Only the user's tap leads here, see `PaykitManageHere`.
    func takeOverSigning(identitySecret: Data) async throws {
        // Where another phone uses the wallet, that one signs.
        guard !PaykitWalletPause.shared.stands else { throw WalletError.NotSigner }
        try checkStillWanted()
        let signer = try await steps.startAccountAgain(
            identitySecret: identitySecret, signerId: nil, dispatchOrigin: dispatchOrigin, loss: nil
        )
        Self.logLosses(of: signer)
        try signerIds.save(signer.signerId)
        try stateStore.changing {
            guard var state = try savedState() else { return }
            if state.restoredSignerId != nil {
                state.restoredSignerId = signer.signerId
            }
            state.signsHere()
            try stateStore.save(state)
        }
        PaykitRingNote.forget(\.isSignedElsewhere)
    }

    /// Keeps the ID it signs by from now on, and answers with it.
    private func restoreSigner(
        _ signerId: Data, identitySecret: Data, restoringSigner: (() async throws -> Data) async throws -> Data
    ) async throws -> Data {
        let restoredId = try await restoringSigner {
            do {
                let signer = try await steps.restoreOwnSigner(identitySecret: identitySecret, signerId: signerId)
                Self.logLosses(of: signer)
                return signer.signerId
            } catch where PaykitWalletService.isStartUnfinished(error) {
                // The signer is back once that start ended, as after the restore.
                return try await finishAccountStart(identitySecret: identitySecret, signerId: signerId).signerId
            }
        }
        try signerIds.save(restoredId)
        return restoredId
    }

    /// Finishes the start of the account that was cut short, see `PaykitWalletService.isStartUnfinished`. The user confirmed that one
    /// already, so nobody is asked, and no other one begins where it can't go on. With the ID it signs by, it takes signing over from
    /// nobody.
    private func finishAccountStart(identitySecret: Data, signerId: Data) async throws -> LocalSigner {
        try checkStillWanted()
        let signer = try await steps.startAccountAgain(
            identitySecret: identitySecret, signerId: signerId, dispatchOrigin: dispatchOrigin, loss: nil
        )
        Logger.info("Finished a start of the Paykit account that was cut short", context: "PaykitWalletService")
        Self.logLosses(of: signer)
        return signer
    }

    private static func logLosses(of signer: LocalSigner) {
        guard !signer.cutOff.isEmpty || signer.recordsReplaced else { return }
        // Each has to connect again. Bitkit's own app does so by itself, once its feed tells that it was removed.
        Logger.warn(
            "Paykit signer restored, apps cut off: \(signer.cutOff.count), records replaced: \(signer.recordsReplaced)",
            context: "PaykitWalletService"
        )
    }

    /// Restores the signer whose records on this phone are damaged. One a restored wallet still brings back is the one its
    /// backup named then, not one of a phone set up since.
    func repairSigner(identitySecret: Data, restoringSigner: (() async throws -> Data) async throws -> Data) async throws {
        if try isRestoring() {
            guard try await bringSignerBack(identitySecret: identitySecret, restoringSigner: restoringSigner) else {
                throw WalletError.SignerRestoreRequired
            }
            return
        }
        guard let signerId = try signerIds.load() else { throw WalletError.SignerRestoreRequired }
        _ = try await restoreSigner(signerId, identitySecret: identitySecret, restoringSigner: restoringSigner)
    }

    /// Starts the account again and keeps the ID it signs by from now on, also for a restore that isn't finished. Without the ID it
    /// signed by before, Paykit would take signing over from another installation.
    ///
    /// Where the signer on this phone can't go on, that call starts nothing, and the account starts by the loss Paykit finds then. That
    /// one isn't kept, as Paykit finishes a start that had begun without it, too.
    ///
    /// - Parameter isFinishing: For a start that was cut short, see `PaykitWalletService.isStartUnfinished`. No other one begins then
    ///   where it can't go on, as only the user's tap does that.
    func startAccountAgain(identitySecret: Data, loss: AccountLoss?, isFinishing: Bool = false) async throws {
        let state = try savedState()
        guard let signerId = try state?.restoredSignerId ?? signerIds.load() else { throw WalletError.SignerRestoreRequired }
        func start(_ loss: AccountLoss?) async throws -> LocalSigner {
            // Where another phone took over, that one signs. Asked right before each start, as it can take over during the survey or
            // the wait for a busy signer.
            guard !PaykitWalletPause.shared.stands else { throw WalletError.NotSigner }
            try checkStillWanted()
            return try await steps.startAccountAgain(
                identitySecret: identitySecret, signerId: signerId, dispatchOrigin: dispatchOrigin, loss: loss
            )
        }
        let signer: LocalSigner
        do {
            signer = try await start(loss)
        } catch where !isFinishing && PaykitWalletService.isSignerStopped(error) {
            let found = try await steps.surveyAccountStart(
                identitySecret: identitySecret, signerId: signerId, dispatchOrigin: dispatchOrigin
            )
            signer = try await start(found.loss)
        }
        Self.logLosses(of: signer)
        try signerIds.save(signer.signerId)
        if var state, state.restoredSignerId != nil {
            state.restoredSignerId = signer.signerId
            try stateStore.save(state)
        }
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
        try keepWhatIsKnown(in: &state)
        state.isRestoring = true
        state.restoredSignerId = try signerIds.load()
        let wallet: Steps.Wallet
        do {
            wallet = try await steps.restore(appId: backup.appId.hexaData, bytes: backup.data)
        } catch let error where Self.isRefusal(ofBackup: error) {
            Logger.warn("Paykit's backup not restored: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
            return nil
        }
        onRestored(backup)
        do {
            // What was learned of the pubky while Paykit restored stays.
            try stateStore.changing {
                try keepWhatIsKnown(in: &state)
                try stateStore.save(state)
            }
        } catch {
            await steps.close(wallet)
            throw error
        }
        return wallet
    }

    /// From the marker before, or from the note where there is none: opening the restored wallet doesn't show that Bitkit signs.
    private func keepWhatIsKnown(in state: inout PaykitEnrollmentState) throws {
        let old = try stateStore.load()
        state.keepWhatIsKnown(ofPubkyIn: old)
        if old == nil, let note = try PaykitRingNote.kept(), note.isSignedElsewhere, PubkyPublicKeyFormat.matches(note.pubky, identity) {
            state.isSignedElsewhere = true
        }
    }

    /// Restores `backup`, the newest one of the app this phone has, over its store, where another phone took over. The next
    /// opening does what is left, as after any restore. On an error the wallet is as it was.
    func takeBack(_ backup: PaykitStoreBackup.Store) async throws {
        guard let saved = try savedState(), let appId = saved.appId, appId.hex == backup.appId else { throw PaykitTakeBack.NoBackup() }
        // Pubky Ring signs for the pubky it approved the app of.
        if !saved.isRingApproved {
            var state = saved
            state.isRestoring = true
            state.restoredSignerId = try signerIds.load()
            // Before the restore, so one that a crash cuts off after it is finished too.
            try stateStore.save(state)
        }
        do {
            try await steps.close(steps.restore(appId: appId, bytes: backup.data))
        } catch {
            try? stateStore.changing {
                var before = saved
                try before.keepWhatIsKnown(ofPubkyIn: stateStore.load())
                try stateStore.save(before)
            }
            throw error
        }
        onRestored(backup)
    }

    /// Paykit checks a backup before it writes any of it, so every refusal is of the backup itself. A store that failed isn't one.
    private static func isRefusal(ofBackup error: Error) -> Bool {
        switch error as? WalletError {
        case .InvalidInput, .NotSent, .Permanent, .Recovery: true
        case let .NeedsUser(failure): failure.code() == "backup_unusable"
        default: false
        }
    }

    func isRestoring() throws -> Bool {
        try savedState()?.isRestoring ?? false
    }

    /// Signs from this installation on, with the signer ID the wallet's backup had when the restore began. False without that ID.
    private func bringSignerBack(
        identitySecret: Data, restoringSigner: (() async throws -> Data) async throws -> Data
    ) async throws -> Bool {
        guard let signerId = try savedState()?.restoredSignerId else { return false }
        let restoredId = try await restoreSigner(signerId, identitySecret: identitySecret, restoringSigner: restoringSigner)
        try stateStore.changing {
            guard var state = try savedState(), state.restoredSignerId == signerId else { throw CancellationError() }
            state.restoredSignerId = restoredId
            state.isSignedElsewhere = nil
            try stateStore.save(state)
        }
        PaykitRingNote.forget(\.isSignedElsewhere)
        return true
    }

    /// Brings the signer back where this wallet signs for the identity. False where another installation does, as Paykit answers, and
    /// where nothing tells that this wallet ever did. Any other failure tells nothing.
    func signsHere(
        identitySecret: Data, restoringSigner: (() async throws -> Data) async throws -> Data
    ) async throws -> Bool {
        let asked = try savedState()?.restoredSignerId
        do {
            return try await bringSignerBack(identitySecret: identitySecret, restoringSigner: restoringSigner)
        } catch WalletError.NotSigner {
            Logger.info("Another installation signs for the restored Paykit identity", context: "PaykitWalletService")
            try stateStore.changing {
                // Not once Bitkit has taken over meanwhile, which the old ID tells nothing about.
                guard try savedState()?.restoredSignerId == asked else { return }
                if AdoptedPubkyReference.current == nil {
                    PaykitRingNote.update(identity) { $0.isSignedElsewhere = true }
                }
                try stateStore.noteSigner(isElsewhere: true)
            }
            return false
        }
    }

    /// Runs `restore` without using up the one of a launch, so the next start can go on after a failure. The ID it goes by is kept since
    /// the wallet was restored, or came with a restore by that one just before, so it takes signing from nobody. None runs once the
    /// opening ended, as its new ID couldn't be kept.
    func restoringKeptSigner(_ restore: () async throws -> Data) async throws -> Data {
        try stateStore.changing {
            if let state = try savedState() {
                try stateStore.save(state)
            }
        }
        return try await restore()
    }

    /// Whether the app of `wallet`, whose feed stopped, left its identity: that shows once the identity's signer did its work,
    /// which is this wallet's own to do.
    func hasLeft(_ wallet: Steps.Wallet, identitySecret: Data) async throws -> Bool {
        guard try await bringSignerBack(identitySecret: identitySecret, restoringSigner: restoringKeptSigner) else { return false }
        let resumed = try await steps.runSigner(identitySecret: identitySecret)
        // Another phone may be the signer by now, whose ID the backup may hold already.
        if let error = resumed.periodicWorkError {
            throw error
        }
        try signerIds.save(resumed.signerId)
        return try await [.left, .removed].contains(steps.readFeed(wallet))
    }

    /// Brings the signer back and ends the restore. Without `identitySecret`, as for an identity Pubky Ring signs for, there is
    /// none to bring back, nor once another installation signs.
    func finishRestore(identitySecret: Data?, restoringSigner: (() async throws -> Data) async throws -> Data) async throws {
        if let identitySecret {
            _ = try await signsHere(identitySecret: identitySecret, restoringSigner: restoringSigner)
        }
        try stateStore.changing {
            guard var state = try savedState() else { return }
            state.isRestoring = nil
            state.restoredSignerId = nil
            try stateStore.save(state)
        }
    }
}

/// Opens an identity's wallet: the one on this device, else the one the wallet backup keeps, else a new one.
struct PaykitWalletOpening<Steps: PaykitEnrollmentSteps> {
    struct Opened {
        let wallet: Steps.Wallet
        /// Set for a restored wallet that read its feed: what is left of the restore, see `PaykitEnrollmentFlow.finishRestore`.
        let unfinished: PaykitEnrollmentFlow<Steps>?
    }

    /// The identity as it is linked from Pubky Ring, nil for one made in Bitkit.
    let adopted: (sourceApp: String, pubky: String)?
    /// Over the store on this device, which `removeStore` replaced with an empty one.
    let flow: () throws -> PaykitEnrollmentFlow<Steps>
    /// The backup to restore, if this device has no wallet of the identity. Throws when it can't be read now, and then
    /// nothing opens: a new wallet in its place would lose what it holds.
    let backup: () async throws -> PaykitStoreBackup.Store?
    /// Keeps that Pubky Ring removed the app, so the wallet stays closed until Ring approves another. False when the marker names another
    /// app by now. Only asked where Ring, or another app it approved, signs.
    var keepsRemoval: (_ appId: Data, _ adopted: (sourceApp: String, pubky: String)) async throws -> Bool = PaykitWalletService.keepRestoredRemoval
    /// Forgets the enrollment of a marker without an app, which Paykit refused as another installation signs.
    var endRefused: (PaykitEnrollmentState) throws -> Void = { _ in }
    /// Clears the way for the next app of the pubky, in the place of `endedApp`, which was removed or left.
    let removeStore: (_ endedApp: Data?) throws -> Void

    func open(identitySecret: Data, restoringSigner: (() async throws -> Data) async throws -> Data) async throws -> Opened {
        let flow = try flow()
        var restored: Steps.Wallet?
        if let backup = try await backup() {
            restored = try await flow.restore(backup)
        }
        let enroll = { (restoringSigner: (() async throws -> Data) async throws -> Data) in
            let next = try self.flow()
            let wallet = try await keepingSigner(next.stateStore) {
                try await next.open(identitySecret: identitySecret, restoringSigner: restoringSigner)
            }
            return Opened(wallet: wallet, unfinished: nil)
        }
        let wallet: Steps.Wallet
        do {
            wallet = if let restored {
                restored
            } else {
                try await keepingSigner(flow.stateStore) {
                    try await flow.open(identitySecret: identitySecret, restoringSigner: restoringSigner)
                }
            }
        } catch where PaykitSdkEnrollmentSteps.hasLeft(error) {
            // The app was closed in the middle of a profile deletion, before the store was deleted.
            try removeStore(flow.stateStore.load()?.appId)
            return try await enroll(restoringSigner)
        }
        do {
            guard try restored != nil || flow.isRestoring() else { return Opened(wallet: wallet, unfinished: nil) }
        } catch {
            // The caller never gets this wallet, so it shuts down here.
            await flow.steps.close(wallet)
            throw error
        }
        var (isSignerBack, isRemoved) = (false, false)
        do {
            switch try await flow.steps.readFeed(wallet) {
            case .current: return Opened(wallet: wallet, unfinished: flow)
            case .unread: return Opened(wallet: wallet, unfinished: nil)
            case .removed: isRemoved = true
            case .left: break
            case .stopped where adopted != nil:
                // Whether the app left shows once Ring did its signer's work, so the next opening asks again.
                return Opened(wallet: wallet, unfinished: nil)
            case .stopped:
                guard try await flow.hasLeft(wallet, identitySecret: identitySecret) else {
                    try await flow.finishRestore(identitySecret: nil, restoringSigner: restoringSigner)
                    return Opened(wallet: wallet, unfinished: nil)
                }
                isSignerBack = true
            }
        } catch {
            // The feed reads again, and the next opening tries what is left of the restore.
            Logger.warn("A restored Paykit wallet's first read failed: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
            return Opened(wallet: wallet, unfinished: nil)
        }
        if isRemoved, adopted != nil {
            // Ring may only share the key, and another Bitkit have cut the app off. Then nobody else would approve the next one.
            do {
                isSignerBack = try await flow.signsHere(identitySecret: identitySecret, restoringSigner: flow.restoringKeptSigner)
            } catch {
                // Nothing changed, so the next opening asks again.
                await flow.steps.close(wallet)
                throw error
            }
        }
        await flow.steps.close(wallet)
        let ended = try flow.stateStore.load()
        let endedApp = ended?.appId
        if isRemoved, !isSignerBack, let endedApp, let adopted, try await keepsRemoval(endedApp, adopted) {
            throw PaykitRingRemoval.RemovedByRing()
        }
        Logger.warn("The restored Paykit app is no longer one of its identity, enrolling a new one", context: "PaykitWalletService")
        // The signer's records go with the store, so the next app's approval restores the signer by the ID the backup has. If that isn't
        // the one this opening went by, it can be another phone's, and that restore stays the one of the launch.
        let isKept = try isSignerBack || flow.signerIds.load() == ended?.restoredSignerId
        try removeStore(endedApp)
        return try await enroll(isKept ? flow.restoringKeptSigner : restoringSigner)
    }

    /// Keeps Paykit's answer that Pubky Ring, or another app it approved, signs for the identity, so only its approval lets Bitkit in.
    /// Where the pubky was made in Bitkit, another phone signs, whose copy of the wallet can be stored later. So an enrollment that no
    /// app came of or before ends, and the next opening looks for that copy again.
    private func keepingSigner(_ store: PaykitEnrollmentStateStore, _ open: () async throws -> Steps.Wallet) async throws -> Steps.Wallet {
        do {
            return try await open()
        } catch WalletError.NotSigner where adopted == nil {
            do {
                if let marker = try store.load() {
                    if marker.isFirst {
                        try endRefused(marker)
                    } else {
                        // One that had an app before: Ring can manage the pubky by now, and then only Ring brings the next.
                        try store.noteSigner(isElsewhere: true)
                    }
                }
            } catch {
                // The next opening is refused again, and ends it then.
                Logger.warn("A refused Paykit enrollment not ended: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
            }
            throw WalletError.NotSigner
        } catch where adopted != nil && PaykitWalletService.isManagedElsewhere(error) {
            guard try store.waitForRing() else {
                // The answer counts, whether or not it can be kept: the next start gets it again.
                try? store.noteSigner(isElsewhere: true)
                throw error
            }
            throw PaykitRingRemoval.RemovedByRing()
        }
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
