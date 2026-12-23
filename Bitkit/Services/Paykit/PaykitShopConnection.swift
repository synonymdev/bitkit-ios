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
/// address, each signed by this app, and then approves the shop. When Pubky Ring manages the pubky, Ring approves the shop
/// first, and the account is shared once it has.
@MainActor
struct PaykitShopConnection {
    typealias Deliver = @Sendable (_ link: String, _ claim: PubkyAuthClaim, _ message: Data) async throws -> Void

    /// What the user chose to share.
    struct Choice: Codable, Equatable {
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
    var ring = PaykitRingShopApproval.shared
    /// Ends when the user leaves the sheet: from then on Pubky Ring isn't opened anymore.
    var visit = PaykitOpenAttempt()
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

    /// Who approves the shop.
    private enum Approver {
        case bitkit(ReviewedApp)
        /// With what Ring said; nil before it was asked.
        case ring(AppApprovalOutcome?)
    }

    /// Nil once Ring has the link: `ring` tells how that ended, and then this goes on with the same link and choice.
    /// - Parameter choice: Nil when the user wasn't asked again because of an answer already made. Once that answer is gone,
    ///   nothing is shared until they are.
    func connect(
        _ request: PubkyAuthRequest,
        shownPublicKey: String?,
        choice: Choice?,
        usdtAddress: () async throws -> String,
        isUsdtEnabled: () -> Bool
    ) async throws -> AppApprovalOutcome? {
        guard let shop = request.shop else { throw PubkyAuthRequestError.unsupportedAppRequest }
        // Before the first wait: after a lock the sheet starts again while its first call goes on, and that one can use up what
        // Ring approved.
        let isApprovedByRing = ring.hasApproved(request.rawUrl)
        let signer = try await approval.open(link: request.rawUrl, shownPublicKey: shownPublicKey)
        let seller = try Seller(secretKeyHex: signer.secretKeyHex)
        // Until the account is shared and the approval's call has ended, so a resume that ends an earlier approval of the shop
        // comes before or after all of it.
        return try await signer.wallet.takeTurn {
            guard try !isApprovedByRing || ring.outcome(of: request.rawUrl, pubky: seller.pubky) != nil else {
                return signer.wallet.progress.outcome(of: request.rawUrl, appId: shop.appId)
            }
            return try await connect(
                request, of: shop, as: seller, signer: signer, choice: choice, usdtAddress: usdtAddress, isUsdtEnabled: isUsdtEnabled
            )
        }
    }

    private func connect(
        _ request: PubkyAuthRequest,
        of shop: PaykitShopRequest,
        as seller: Seller,
        signer: PaykitAppSigner,
        choice: Choice?,
        usdtAddress: () async throws -> String,
        isUsdtEnabled: () -> Bool
    ) async throws -> AppApprovalOutcome? {
        // Before anything is shared, so a link Paykit refuses gets nothing.
        let approver = try await approver(of: request.rawUrl, shop: shop, seller: seller, signer: signer)
        let owner = seller.shop(appId: shop.appId)
        let made = answer(for: request, in: signer.wallet)
        guard let choice = choice ?? made.map({ Choice(accountName: "", accountId: $0.accountId) }) else { throw CancellationError() }

        var sharedAddress: String?
        if made == nil, request.bitkitClaim?.sharesUsdt == true, isUsdtEnabled(), let approvedAddress = choice.usdtAddress {
            sharedAddress = try await usdtAddress()
            guard sharedAddress == approvedAddress else { throw PubkyAuthRequestError.invalidPaymentDetails }
        }
        if case .ring(nil) = approver {
            try visit.check()
            // In the wallet, too: once it closed, what Ring had is forgotten and stays so.
            try await signer.wallet.run { _ in try await ring.ask(link: request.rawUrl, pubky: seller.pubky, choice: choice) }
            return nil
        }
        signer.wallet.progress.beginApproval(shop.appId, link: request.rawUrl)
        guard let claim = request.bitkitClaim else {
            let outcome = try await approve(shop, of: request, by: approver, signer: signer)
            ring.end(request.rawUrl)
            return outcome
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
                // One made before may have reached the shop.
                if made == nil {
                    answers.withLock { $0[key] = nil }
                }
                ring.end(request.rawUrl)
            }
            // While an answer is kept the shop may have the account already, so it stays watched.
            if isNew, answers.withLock({ $0[key] }) == nil {
                await cancelSetup(attempt)
            }
            throw error
        }

        let outcome = try await approve(shop, of: request, by: approver, signer: signer)
        // Ring finishes its own approval, so there the account is all that was left.
        let isFinished = if case .ring = approver {
            true
        } else {
            outcome == .completed
        }
        if isNew, isFinished {
            try await accountManager.markSetupActive(attempt: attempt)
        }
        ring.end(request.rawUrl)
        return outcome
    }

    /// Ring is asked only for a pubky linked from it that Bitkit may not sign for. What it approved isn't reviewed again.
    private func approver(
        of link: String, shop: PaykitShopRequest, seller: Seller, signer: PaykitAppSigner
    ) async throws -> Approver {
        if let outcome = try ring.outcome(of: link, pubky: seller.pubky) {
            return .ring(outcome)
        }
        do {
            let app = try await approval.review(link: link, signer: signer)
            try await approval.requireFreeLabel(for: shop, signer: signer)
            return .bitkit(app)
        } catch WalletError.NotSigner where ring.isLinked(seller.pubky) {
            return .ring(nil)
        }
    }

    /// Keeps what the shop calls itself, as Paykit doesn't. Only now: a link nobody approves changes no connected shop's name.
    private func approve(
        _ shop: PaykitShopRequest, of request: PubkyAuthRequest, by approver: Approver, signer: PaykitAppSigner
    ) async throws -> AppApprovalOutcome? {
        try await signer.wallet.run { _ in records.setName(request.clientID, of: shop.appId, identity: signer.wallet.publicKey) }
        defer { NotificationCenter.default.post(name: PaykitAuthorizedApps.changedNotification, object: nil) }
        switch approver {
        case let .bitkit(app):
            return try await approval.approve(app, of: shop, link: request.rawUrl, signer: signer)
        case let .ring(outcome):
            if let outcome {
                signer.wallet.progress.endApproval(shop.appId, link: request.rawUrl, outcome)
            }
            return outcome
        }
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
            guard "0x" + address.hex == usdtAddress.lowercased(), address.count == 20 else { throw PubkyAuthRequestError.invalidPaymentDetails }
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
            var secret = secretKeyHex.hexaData
            defer { secret.resetBytes(in: 0 ..< secret.count) }
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret).publicKey.rawRepresentation
            pubky = try String(PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex).dropFirst("pubky".count))
        }

        func shop(appId: Data) -> WatchOnlyAccountShop {
            WatchOnlyAccountShop(appId: appId.hex, sellerPubky: pubky)
        }
    }
}
