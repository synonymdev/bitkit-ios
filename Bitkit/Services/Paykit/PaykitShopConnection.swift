import BitkitCore
import CryptoKit
import Foundation
import Paykit

/// The answer made for one sign-in link. Delivery can fail after the shop got it, so a retry sends the same bytes again.
struct PaykitShopAnswer {
    struct Key: Hashable {
        let requestHash: Data
        let claim: PubkyAuthClaim
    }

    let accountId: UUID
    let sharesUsdt: Bool
    let message: Data
    var isDelivered = false
}

/// Connects the shop whose sign-in link the user accepted: shares the account it watches and, if the user agreed, their USDT
/// address, each signed by this app, and then approves the shop.
@MainActor
struct PaykitShopConnection {
    typealias Deliver = @Sendable (_ link: String, _ claim: PubkyAuthClaim, _ message: Data) async throws -> Void

    /// What the user chose to share.
    struct Choice {
        var accountName: String
        /// An active account to share again; nil makes a new one.
        var accountId: UUID?
        /// The address the user saw as available when they agreed to share it; nil shares none.
        var usdtAddress: String?
    }

    static let accountLabel = "paykit-server/v1/watch-only-account"
    static let usdtLabel = "paykit-server/v1/usdt-address"
    private static let messageVersion: UInt8 = 2

    var accountManager = WatchOnlyAccountManager.shared
    var approval = PaykitAppApproval()
    var records = PaykitAppRecords()
    var deliver: Deliver = { link, claim, message in
        try await pubkyDeliverCompanionMessage(
            authUrl: link, queryParameter: PubkyAuthClaim.queryParameter, claimType: claim.rawValue, message: message
        )
    }

    /// The answer already made for a shop's link, with an account of the current Bitcoin wallet.
    func answer(
        for request: PubkyAuthRequest, in wallet: PaykitSigningWallet? = PaykitWalletService.currentSigningWallet
    ) -> PaykitShopAnswer? {
        guard let shop = request.shop, let claim = request.bitkitClaim,
              let answer = wallet?.shopAnswers.withLock({ $0[.init(requestHash: shop.requestHash, claim: claim)] }),
              accountManager.currentAccount(id: answer.accountId) != nil
        else { return nil }
        return answer
    }

    /// - Parameter choice: Nil when the user wasn't asked again because of an answer already made. Once that answer is gone,
    ///   nothing is shared until they are.
    func connect(
        _ request: PubkyAuthRequest,
        shownPublicKey: String?,
        choice: Choice?,
        usdtAddress: () async throws -> String,
        isUsdtEnabled: () -> Bool
    ) async throws -> AppApprovalOutcome {
        guard let shop = request.shop else { throw PubkyAuthRequestError.unsupportedAppRequest }
        let signer = try await approval.open(link: request.rawUrl, shownPublicKey: shownPublicKey)
        // Before anything is shared, so a link Paykit refuses gets nothing.
        let app = try await approval.review(link: request.rawUrl, signer: signer)
        try await approval.requireFreeLabel(for: shop, signer: signer)
        try await signer.wallet.run { _ in records.setName(request.clientID, of: shop.appId, identity: signer.wallet.publicKey) }
        guard let claim = request.bitkitClaim else { return try await approval.approve(app, of: shop, signer: signer) }
        let seller = try Seller(secretKeyHex: signer.secretKeyHex)
        let owner = seller.shop(appId: shop.appId)
        let made = answer(for: request, in: signer.wallet)
        guard let choice = choice ?? made.map({ Choice(accountName: "", accountId: $0.accountId) }) else { throw CancellationError() }

        var sharedAddress: String?
        if made == nil, claim.sharesUsdt, isUsdtEnabled(), let approvedAddress = choice.usdtAddress {
            sharedAddress = try await usdtAddress()
            guard sharedAddress == approvedAddress else { throw PubkyAuthRequestError.invalidPaymentDetails }
        }

        // From here on in the wallet of the approval: once it closed, nothing is set up, signed or sent.
        let account = try await signer.wallet.run { _ in
            try await self.account(for: request, owner: owner, made: made, choice: choice)
        }
        let attempt = try accountManager.acquireSetupAuthorizationAttempt(id: account.id)
        defer { accountManager.finishSetupAuthorizationAttempt(attempt) }
        let isNew = account.setupState != .active
        let answers = signer.wallet.shopAnswers
        let key = PaykitShopAnswer.Key(requestHash: shop.requestHash, claim: claim)
        do {
            try await signer.wallet.run { _ in
                // The shop can use the account as soon as it has it, so the account is tracked before it is sent.
                if isNew {
                    try await accountManager.beginSetupAuthorization(attempt: attempt)
                } else {
                    try await accountManager.trackReusedAccount(id: account.id)
                }
                guard made?.isDelivered != true else { return }
                func make(usdtAddress: String?) async throws -> PaykitShopAnswer {
                    try await makeAnswer(account: account, shop: shop, seller: seller, signer: signer, usdtAddress: usdtAddress)
                }
                var answer = if let made {
                    made
                } else {
                    try await make(usdtAddress: sharedAddress)
                }
                if answer.sharesUsdt, !isUsdtEnabled() {
                    answer = try await make(usdtAddress: nil)
                }
                try await accountManager.setShop(owner, id: account.id) { [answer] in
                    try await signer.wallet.run { _ in
                        answers.withLock { $0[key] = answer }
                        try await deliver(request.rawUrl, claim, answer.message)
                    }
                }
                answers.withLock { $0[key]?.isDelivered = true }
            }
        } catch {
            if Self.isBeforeSending(error) {
                answers.withLock { $0[key] = nil }
            }
            // While an answer is kept the shop may have the account already, so it stays watched.
            if isNew, answers.withLock({ $0[key] }) == nil {
                await cancelSetup(attempt)
            }
            throw error
        }

        let outcome = try await approval.approve(app, of: shop, signer: signer)
        if isNew, outcome == .completed {
            try await accountManager.markSetupActive(attempt: attempt)
        }
        return outcome
    }

    /// An answer keeps its account; otherwise an unfinished setup goes on before the user's choice counts.
    private func account(
        for request: PubkyAuthRequest, owner: WatchOnlyAccountShop, made: PaykitShopAnswer?, choice: Choice
    ) async throws -> WatchOnlyAccountRecord {
        if let made {
            guard let account = accountManager.currentAccount(id: made.accountId) else {
                throw WatchOnlyAccountError.authorizationAccountMissing
            }
            return account
        }
        if let unfinished = accountManager.unfinishedAccount(authUrl: request.rawUrl, shop: owner) {
            return unfinished
        }
        if let accountId = choice.accountId {
            return try await accountManager.reusableAccount(id: accountId)
        }
        return try await accountManager.prepareUnsignedClaim(authUrl: request.rawUrl, name: choice.accountName).0
    }

    private func makeAnswer(
        account: WatchOnlyAccountRecord, shop: PaykitShopRequest, seller: Seller, signer: PaykitAppSigner, usdtAddress: String?
    ) async throws -> PaykitShopAnswer {
        let payload = try WatchOnlyAccountClaimCodec.encode(record: account)
        let accountStatement = try await signer.wallet.signStatement(
            label: Self.accountLabel, fields: [shop.requestHash, seller.key, payload]
        )
        var message = Data([Self.messageVersion]) + payload + accountStatement.signature + accountStatement.certificate
        if let usdtAddress {
            let address = usdtAddress.dropFirst("0x".count).hexaData
            guard address.count == 20 else { throw PubkyAuthRequestError.invalidPaymentDetails }
            let statement = try await signer.wallet.signStatement(label: Self.usdtLabel, fields: [shop.requestHash, seller.key, address])
            message += address + statement.signature
        }
        return PaykitShopAnswer(accountId: account.id, sharesUsdt: usdtAddress != nil, message: message)
    }

    private func cancelSetup(_ attempt: WatchOnlyAccountAuthorizationAttempt) async {
        do {
            try await accountManager.cancelSetupAuthorization(attempt: attempt)
        } catch {
            Logger.error("Failed to unload incomplete watch-only account: \(error)", context: "PaykitShopConnection")
        }
    }

    /// Whether bitkit-core gave up before it sent anything, so that sending the same bytes again can't help either.
    nonisolated static func isBeforeSending(_ error: Error) -> Bool {
        switch error {
        case PubkyCompanionClaimError.InvalidAuthUrl, PubkyCompanionClaimError.InvalidClaim, PubkyCompanionClaimError.EncryptionFailure: true
        default: false
        }
    }
}

extension PaykitShopConnection {
    /// The identity the shop signs in with.
    struct Seller {
        /// The 32 bytes of its public key.
        let key: Data
        /// The same key in z-base-32, without the `pubky` prefix.
        let pubky: String

        init(secretKeyHex: String) throws {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: secretKeyHex.hexaData).publicKey.rawRepresentation
            pubky = try String(PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex).dropFirst("pubky".count))
        }

        func shop(appId: Data) -> WatchOnlyAccountShop {
            WatchOnlyAccountShop(appId: appId.hex, sellerPubky: pubky)
        }
    }
}
