import Foundation
import os
import Paykit

/// The one takeover of signing that a tap of the user asks for.
final class PaykitSigningTakeOver: Sendable {
    private struct State {
        var isDone = false
        var failure: Error?
    }

    /// The identity the tap was for.
    let identity: String
    private let mayStart: @Sendable () async -> Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(identity: String, mayStart: @escaping @Sendable () async -> Bool) {
        self.identity = identity
        self.mayStart = mayStart
    }

    var isDone: Bool {
        state.withLock { $0.isDone }
    }

    /// Whether its call was made and has its answer.
    var isAnswered: Bool {
        state.withLock { $0.isDone || $0.failure != nil }
    }

    /// Makes `call` once for the tap: one that failed is not made again, and one refused because the signer is busy hasn't started.
    func once(_ call: () async throws -> Void) async throws {
        let (isDone, failure) = state.withLock { ($0.isDone, $0.failure) }
        if let failure {
            throw failure
        }
        guard !isDone else { return }
        while true {
            guard await mayStart() else { throw CancellationError() }
            do {
                try await call()
                return state.withLock { $0.isDone = true }
            } catch WalletError.Storage(failure: .InUse) {
                try await Task.sleep(for: .seconds(1))
            } catch {
                state.withLock { $0.failure = error }
                throw error
            }
        }
    }
}

/// What the tap on "Manage this pubky in Bitkit" does, for a pubky made in Bitkit that another installation signs for. Only that tap
/// leads here: nothing runs it by itself. A run that was cut short is finished by the next tap.
struct PaykitManageHere {
    /// How long the screen waits before it says that nothing is confirmed yet. The run goes on.
    static let answerLimit = Duration.seconds(9)

    var secretKeyHex: () -> String? = { PaykitManageHere.ownSecretKeyHex() }
    var mayStart: @Sendable (_ identity: String) async -> Bool = { await PaykitManageHere.isStillWanted(for: $0) }
    /// A sign-in that waits for Pubky Ring ends with the tap, so its approval replaces nothing afterwards.
    var endRingSignIn: () async -> Void = { await PaykitWalletService.shared.ringSignIn.stop() }
    /// Signs in with the own key, also while a refused session waits for Ring, and ends the session Ring granted.
    var takeSession: (_ secretKeyHex: String, _ identity: String) async throws -> Void = { try await PaykitManageHere.takeSession($0, $1) }
    var signer: (_ secretKeyHex: String) async -> PaykitAppSigner? = { await PaykitAppApproval().openSigner($0) }
    /// Opens the wallet, whose enrollment takes over where it has to sign for a new app.
    var openWallet: (PaykitSigningTakeOver) async -> Error? = { await PaykitManageHere.open(with: $0) }
    var didTakeOver: () async -> Void = { PaykitManageHere.finished() }

    private static let running = OSAllocatedUnfairLock<Task<Void, Error>?>(initialState: nil)
    private static let takingOver = OSAllocatedUnfairLock<PaykitSigningTakeOver?>(initialState: nil)

    /// Whether the screen offers it: the key is Bitkit's own, and no other phone uses the wallet, which "Use This Phone" is for.
    static func canManage(secretKeyHex: () -> String? = { ownSecretKeyHex() }, isPaused: Bool = PaykitWalletPause.shared.stands) -> Bool {
        !isPaused && secretKeyHex() != nil
    }

    /// The run a tap began that isn't over, which a screen that comes back waits for instead of loading anything.
    static var current: Task<Void, Error>? {
        running.withLock { $0 }
    }

    /// What an opening of the wallet takes over with while a run is under way.
    static var takeOverUnderWay: PaykitSigningTakeOver? {
        takingOver.withLock { $0 }
    }

    /// Runs it, whether or not the screen stays. A tap while one runs waits for that one.
    static func start(_ managing: PaykitManageHere = PaykitManageHere()) -> Task<Void, Error> {
        running.withLock { current in
            if let current {
                return current
            }
            let task = Task {
                defer { running.withLock { $0 = nil } }
                try await managing.run()
            }
            current = task
            return task
        }
    }

    /// Waits for `task`, and calls `unconfirmed` once where it has no answer after `limit`.
    @MainActor
    static func follow(_ task: Task<Void, Error>, limit: Duration = answerLimit, unconfirmed: @escaping @MainActor () -> Void) async throws {
        let waiting = Task { @MainActor in
            try await Task.sleep(for: limit)
            unconfirmed()
        }
        defer { waiting.cancel() }
        try await task.value
    }

    func run() async throws {
        guard let secretKeyHex = secretKeyHex() else { throw WalletError.NotSigner }
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        let takeOver = PaykitSigningTakeOver(identity: identity) { [mayStart] in await mayStart(identity) }
        guard await mayStart(identity) else { throw CancellationError() }
        await endRingSignIn()
        try await takeSession(secretKeyHex, identity)

        var signer = await signer(secretKeyHex)
        if signer == nil {
            Self.takingOver.withLock { $0 = takeOver }
            defer { Self.takingOver.withLock { $0 = nil } }
            var failure = await openWallet(takeOver)
            signer = await self.signer(secretKeyHex)
            // A start that was under way at the tap goes without the takeover, and is refused as before.
            if signer == nil, !takeOver.isAnswered {
                failure = await openWallet(takeOver)
                signer = await self.signer(secretKeyHex)
            }
            if signer == nil {
                throw failure ?? PaykitAppApprovalError.walletUnavailable
            }
        }
        if let signer, !takeOver.isDone {
            var identitySecret = signer.secretKeyHex.hexaData
            defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
            try await takeOver.once { try await signer.wallet.takeOverSigning(identitySecret: identitySecret) }
        }
        await didTakeOver()
    }

    // MARK: - Live

    /// Nil for a pubky linked from Pubky Ring.
    static func ownSecretKeyHex() -> String? {
        guard AdoptedPubkyReference.current == nil else { return nil }
        return PaykitWalletService.heldSecretKeyHex(adopted: nil)
    }

    /// Not once a sign-out or wipe came, or another phone took over the wallet.
    private static func isStillWanted(for identity: String) async -> Bool {
        guard await PaykitWalletService.allowsOpen(), !PaykitWalletPause.shared.stands else { return false }
        return PubkyPublicKeyFormat.matches(PaykitWalletService.heldIdentity(), identity)
    }

    private static func takeSession(_ secretKeyHex: String, _ identity: String) async throws {
        try await PubkySessionService.shared.signInToManage(secretKeyHex: secretKeyHex)
        // Bitkit's own session is there before the takeover, which Paykit can finish by itself once it began.
        try PaykitWalletService.endGivenUpSession(KeychainPaykitEnrollmentStateStore().endRingSession(of: identity))
    }

    private static func open(with takeOver: PaykitSigningTakeOver) async -> Error? {
        await PaykitWalletService.shared.start()
    }

    private static func finished() {
        PaykitWalletService.signedElsewherePubky.withLock { $0 = nil }
        let lost = PaykitAccountLoss.shared
        lost.signerFound(isStopped: false, at: lost.version)
        PaykitWalletService.readFeedNow(alsoAfterFailure: true)
        // Apps the start of the account cut off are taken off the identity, and Bitkit's own removed one is enrolled again.
        Task { await PaykitAuthorizedApps().accountStartedAgain() }
    }
}
