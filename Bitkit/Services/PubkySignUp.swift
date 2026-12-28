import BitkitCore
import Foundation

/// Registers a pubky on the homeserver Homegate names.
actor PubkySignUp {
    static let shared = PubkySignUp()

    struct Homeserver: Equatable {
        let publicKey: String
        let signupCode: String?
    }

    private static let maxTries = 3
    private static let retryWindow = Duration.seconds(10)

    private let checkEpoch: @Sendable (Int) async throws -> Void
    private let findHomeserver: @Sendable () async throws -> Homeserver
    private let register: @Sendable (String, Homeserver, Int) async throws -> Void
    private let signIn: @Sendable (String, Int) async throws -> Void
    private let retryDelay: Duration
    /// Kept until its code is spent, as Homegate gives out only a few: the user's next try uses it again.
    private var unspent: Homeserver?

    init(
        checkEpoch: @escaping @Sendable (Int) async throws -> Void = { try await PubkyService.checkSignIn($0) },
        findHomeserver: @escaping @Sendable () async throws -> Homeserver = { try await PubkySignUp.liveHomeserver() },
        register: @escaping @Sendable (String, Homeserver, Int) async throws -> Void = { secretKeyHex, homeserver, epoch in
            _ = try await PubkyService.signUp(
                secretKeyHex: secretKeyHex, homeserverZ32: homeserver.publicKey, signupCode: homeserver.signupCode, epoch: epoch
            )
        },
        signIn: @escaping @Sendable (String, Int) async throws -> Void = { _ = try await PubkyService.signIn(secretKeyHex: $0, epoch: $1) },
        retryDelay: Duration = .seconds(2)
    ) {
        self.checkEpoch = checkEpoch
        self.findHomeserver = findHomeserver
        self.register = register
        self.signIn = signIn
        self.retryDelay = retryDelay
    }

    /// Signs up, or in when the pubky may have an account already. When neither works, it throws why the sign-up failed. `epoch` is
    /// from before the key was read, so a sign-out or wipe since then ends every step.
    func signUpOrSignIn(secretKeyHex: String, epoch: Int) async throws {
        do {
            try await signUp(secretKeyHex: secretKeyHex, epoch: epoch)
        } catch {
            guard Self.mayHaveAccount(after: error) else { throw error }
            Logger.info("signUp failed (likely already registered), trying signIn: \(error)", context: "PubkySignUp")
            do {
                try await signIn(secretKeyHex, epoch)
            } catch let signInError {
                Logger.warn("signIn after the failed signUp failed too: \(signInError)", context: "PubkySignUp")
                throw error
            }
        }
    }

    /// A sign-up that got no answer is tried again with the same code. The core makes that safe: it finds an account an
    /// earlier try made instead of making another. `epoch` as for `signUpOrSignIn`.
    func signUp(secretKeyHex: String, epoch: Int) async throws {
        // Homegate gives out few codes, so it isn't asked for a sign-up that is over already.
        try await checkEpoch(epoch)
        let homeserver = if let unspent {
            unspent
        } else {
            try await findHomeserver()
        }
        unspent = homeserver
        let deadline = ContinuousClock.now + Self.retryWindow
        for attempt in 1 ... Self.maxTries {
            do {
                try await register(secretKeyHex, homeserver, epoch)
                unspent = nil
                return
            } catch PubkyError.Transport where attempt < Self.maxTries && ContinuousClock.now + retryDelay < deadline {
                Logger.info("signUp got no answer, trying again", context: "PubkySignUp")
                try await Task.sleep(for: retryDelay)
            } catch {
                if case PubkyError.SignupCodeRejected = error {
                    unspent = nil
                }
                throw error
            }
        }
    }

    /// A sign-up without an answer says nothing about an account, and a sign-out or wipe ended this one for good.
    private static func mayHaveAccount(after error: Error) -> Bool {
        switch error {
        case PubkyError.Transport, PubkyServiceError.identityChanged, is CancellationError: false
        default: true
        }
    }

    private static func liveHomeserver() async throws -> Homeserver {
        if let publicKey = Env.e2eHomeserverPubky {
            return Homeserver(publicKey: publicKey, signupCode: nil)
        }
        let homegate = try await PubkyProfileManager.fetchHomegateSignupCode()
        return Homeserver(publicKey: homegate.homeserverPubky, signupCode: homegate.signupCode)
    }
}
