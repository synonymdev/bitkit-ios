import Foundation
import Paykit
import Security

/// What self-enrollment keeps across a kill: the reference and the three auth values every retry must repeat, and, once
/// installed, the App ID. It lives in the keychain as this-device-only, so it is the marker naming this installation's
/// App ID: a store copied to another device, or restored from a backup, finds no marker there and enrolls anew.
/// `identity` names the Pubky public key it enrolled and `scopes` the scopes it asked for (`WalletScopes.recordKey`); a
/// marker for another identity or other scopes, or one saved before either was recorded, starts a fresh enrollment.
struct PaykitEnrollmentState: Codable, Equatable {
    var reference: Data
    var clientKey: Data
    var authSecret: Data
    var appId: Data?
    var identity: String?
    var scopes: String?
    /// The homeserver session Pubky Ring granted with its approval, for an identity Ring signs for.
    var ringSession: String?

    static func fresh(
        identity: String,
        scopes: String,
        random: (Int) throws -> Data = PaykitEnrollmentState.secureRandom
    ) throws -> Self {
        try Self(reference: random(16), clientKey: random(32), authSecret: random(32), appId: nil, identity: identity, scopes: scopes)
    }

    func matches(identity: String, scopes: String) -> Bool {
        self.identity == identity && self.scopes == scopes
    }

    static func secureRandom(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw WalletError.RandomUnavailable }
        return bytes
    }
}

protocol PaykitEnrollmentStateStore {
    func load() throws -> PaykitEnrollmentState?
    func save(_ state: PaykitEnrollmentState) throws
}

struct KeychainPaykitEnrollmentStateStore: PaykitEnrollmentStateStore {
    func load() throws -> PaykitEnrollmentState? {
        try Keychain.load(key: .paykitEnrollment).map { try JSONDecoder().decode(PaykitEnrollmentState.self, from: $0) }
    }

    func save(_ state: PaykitEnrollmentState) throws {
        try Keychain.upsert(key: .paykitEnrollment, data: JSONEncoder().encode(state))
    }
}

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
    func restoreOwnSigner(identitySecret: Data) async throws
    func accept(reference: Data, identity: Data, claim: Data) async throws
    func complete(reference: Data) async throws -> Wallet
    func load(appId: Data) async throws -> Wallet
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

    func restoreOwnSigner(identitySecret: Data) async throws {
        try await host.restoreOwnSigner(identitySecret: identitySecret)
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
    let clientId: String
    let identity: String
    var scopes = PaykitSdkEnrollmentSteps.scopes.recordKey
    var random: (Int) throws -> Data = PaykitEnrollmentState.secureRandom

    /// Opens the app this device enrolled before, or enrolls it. Only an enrollment can take over signing, so of two
    /// devices with the same identity the one set up last signs, and the other never takes that back when it opens.
    func open(identitySecret: Data, dispatchOrigin: String, takeSignerRestore: () throws -> Void) async throws -> Steps.Wallet {
        if let appId = try savedState()?.appId {
            return try await steps.load(appId: appId)
        }
        return try await enroll(identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, takeSignerRestore: takeSignerRestore)
    }

    private func savedState() throws -> PaykitEnrollmentState? {
        try stateStore.load().flatMap { $0.matches(identity: identity, scopes: scopes) ? $0 : nil }
    }

    /// Restores the signer here when another installation signs for the identity, or this one no longer has its signer:
    /// after a reinstall, on a restored wallet or on a second device. `takeSignerRestore` throws when none may run.
    private func enroll(
        identitySecret: Data, dispatchOrigin: String, takeSignerRestore: () throws -> Void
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
            try takeSignerRestore()
            try await steps.restoreOwnSigner(identitySecret: identitySecret)
            approval = try await approve()
        }
        try await steps.accept(reference: state.reference, identity: approval.identity, claim: approval.claim)
        let wallet = try await steps.complete(reference: state.reference)
        state.appId = info.appId
        do {
            try stateStore.save(state)
        } catch {
            // The caller only closes a wallet it gets back, so one that never reaches it shuts down here.
            await steps.close(wallet)
            throw error
        }
        return wallet
    }
}

extension WalletScopes {
    /// Every scope, in a fixed order, so an enrollment marker can tell whether it asked for the scopes this build asks for.
    var recordKey: String {
        var parts: [String] = []
        let flags = [
            ("pay", pay), ("request", request), ("allowance", allowance), ("allowanceExecute", allowanceExecute),
            ("contacts", contacts), ("manageContacts", manageContacts), ("recovery", recovery),
        ]
        parts += flags.compactMap { $0.1 ? $0.0 : nil }
        parts += requestLabels.map { "request_label:\($0)" }
        parts += extensions.map { "extension:\($0)" }
        return parts.joined(separator: ",")
    }
}
