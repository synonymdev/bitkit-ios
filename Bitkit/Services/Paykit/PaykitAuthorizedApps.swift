import BitkitCore
import Foundation
import os
import Paykit

/// An app that may use this identity, as Authorized Apps shows it.
struct PaykitAuthorizedApp: Identifiable, Equatable {
    enum Status: Equatable {
        case thisDevice
        case connected
        case expired
        /// The user disconnected it, and Bitkit still has to end a part of its access.
        case disconnected
    }

    enum Kind: Equatable {
        /// Requests payments for the user and can't spend.
        case service
        /// Requests payments, pays with this identity from its own balance and manages its contacts.
        case wallet
        /// This phone doesn't hold the app's certificate, or doesn't know what its rights add up to.
        case unknown
    }

    let appId: Data
    /// What the app calls itself; nil when it wasn't approved on this phone.
    let name: String?
    /// Nil when this phone doesn't hold the app's certificate.
    let scopes: [AppScope]?
    let expiresAt: Date?
    let status: Status

    var id: Data {
        appId
    }

    var kind: Kind {
        guard let scopes else { return .unknown }
        if PaykitShopRequest.label(in: scopes) != nil {
            return .service
        }
        // The texts for a wallet name all three.
        return [.pay, .request, .manageContacts].allSatisfy(scopes.contains) ? .wallet : .unknown
    }
}

/// What Bitkit keeps about the apps of its identities besides Paykit's own records. By identity, as an app can have the same ID
/// for each that connects it.
struct PaykitAppRecords {
    private static let namesKey = "paykitAppNames"
    private static let disconnectedKey = "paykitDisconnectedApps"
    /// Each change reads all records and writes them back.
    private static let writing = OSAllocatedUnfairLock()

    var defaults = UserDefaults.standard

    func name(of appId: Data, identity: String) -> String? {
        names[identity]?[appId.hex]
    }

    func setName(_ name: String, of appId: Data, identity: String) {
        Self.writing.withLock {
            var names = names
            names[identity, default: [:]][appId.hex] = name
            defaults.set(names, forKey: Self.namesKey)
        }
    }

    /// The removed apps with nothing left to end. Paykit lists a removed app for good, so without this it would be ended at
    /// every start.
    func isDisconnected(_ appId: Data, identity: String) -> Bool {
        disconnected[identity]?.contains(appId.hex) == true
    }

    func setDisconnected(_ appId: Data, identity: String) {
        Self.writing.withLock {
            guard !isDisconnected(appId, identity: identity) else { return }
            var disconnected = disconnected
            disconnected[identity, default: []].append(appId.hex)
            defaults.set(disconnected, forKey: Self.disconnectedKey)
        }
    }

    private var names: [String: [String: String]] {
        defaults.dictionary(forKey: Self.namesKey) as? [String: [String: String]] ?? [:]
    }

    private var disconnected: [String: [String]] {
        defaults.dictionary(forKey: Self.disconnectedKey) as? [String: [String]] ?? [:]
    }
}

/// Lists the apps of the identity Bitkit holds, and disconnects them.
struct PaykitAuthorizedApps {
    private static let context = "PaykitAuthorizedApps"
    /// Posted when the list may have changed without the screen's doing.
    static let changedNotification = Notification.Name("PaykitAuthorizedAppsChanged")

    var approval = PaykitAppApproval()
    var records = PaykitAppRecords()
    var ownAppId: () async throws -> Data = {
        guard let wallet = await PaykitWalletService.shared.nativeWallet else { throw PaykitAppApprovalError.walletUnavailable }
        return try await wallet.appId()
    }

    /// The App ID that the enrollment of `identity` noted as removed: one this phone had before.
    var removedAppId: (_ identity: String) -> Data? = { identity in
        guard let marker = try? KeychainPaykitEnrollmentStateStore().load(), PubkyPublicKeyFormat.matches(marker.identity, identity)
        else { return nil }
        return marker.removedAppId
    }

    var endGrants: (_ secretKeyHex: String, _ path: String) async throws -> Void = { secretKeyHex, path in
        try await PubkyService.configureClient()
        _ = try await pubkyRevokeGrantsForPath(secretKeyHex: secretKeyHex, path: path)
    }

    /// This phone's own app first. An app the user disconnected stays in the list until all of its access has ended.
    func load(now: Date = Date()) async throws -> [PaykitAuthorizedApp] {
        let signer = try await approval.open()
        let ownAppId = try await ownAppId()
        let summaries: [AppSummaryView]
        do {
            summaries = try await self.summaries(signer)
        } catch where signer.wallet.saysElsewhere(error) || PaykitWalletService.isStartUnfinished(error) || error is UnfinishedStep {
            throw WalletError.NotSigner
        }
        let apps = summaries
            .filter { !hasEnded($0, identity: signer.wallet.publicKey) }
            .map { app in
                let expiresAt = app.expiresAtMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                let status: PaykitAuthorizedApp.Status = if app.appId == ownAppId {
                    .thisDevice
                } else if app.isRevoked {
                    .disconnected
                } else if let expiresAt, expiresAt <= now {
                    .expired
                } else {
                    .connected
                }
                let name = status == .thisDevice ? PubkySessionService.clientID : records.name(of: app.appId, identity: signer.wallet.publicKey)
                return PaykitAuthorizedApp(appId: app.appId, name: name, scopes: app.scopes, expiresAt: expiresAt, status: status)
            }
        return apps.filter { $0.status == .thisDevice } + apps.filter { $0.status != .thisDevice }
    }

    /// Ends the app's access for good. It throws only while the app is still connected: what is left to do after that is done by
    /// `finishDisconnects`.
    func disconnect(_ appId: Data) async throws {
        try await disconnect(appId, signer: approval.open())
    }

    /// Goes on with the disconnects that were cut short, for the app's start and its return to the front. It asks nothing, and
    /// what fails is tried again the next time. One run at a time: both can come at once.
    func finishDisconnects() async {
        guard !approval.isOwnKeyHeldBack(), let secretKeyHex = approval.secretKeyHex(),
              let signer = await approval.openSigner(secretKeyHex)
        else { return }
        let isFinishing = signer.wallet.isFinishingDisconnects
        guard isFinishing.withLock({ isRunning in
            defer { isRunning = true }
            return !isRunning
        }) else { return }
        defer { isFinishing.withLock { $0 = false } }
        do {
            for app in try await summaries(signer) where app.isRevoked && !hasEnded(app, identity: signer.wallet.publicKey) {
                // Ring can end the session while the wallet answers.
                guard !approval.isOwnKeyHeldBack() else { return }
                try await disconnect(app.appId, signer: signer)
            }
        } catch WalletError.NotSigner {
            return
        } catch {
            Logger.warn("App disconnects did not resume: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Takes the apps that a start of the account cut off out of the identity and ends their grants, instead of at the next return to the
    /// app. An open list follows.
    func accountStartedAgain() async {
        await BackgroundTime.during("paykit app changes") {
            await PaykitAppApproval.tell(approval.resume())
            await finishDisconnects()
        }
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }

    /// Each step can be repeated, so a disconnect that was cut short starts over.
    private func disconnect(_ appId: Data, signer: PaykitAppSigner) async throws {
        let path: String
        var isRemoved = false
        do {
            let revoked = try await approval.callSigner(signer) { try await $0.revokeApp(identitySecret: $1, appId: appId) }
            path = revoked.appRecordPath
            isRemoved = revoked.standing == .removed
        } catch {
            // Paykit can keep the revocation and still fail.
            guard let app = try? await summaries(signer).first(where: { $0.appId == appId }), app.isRevoked else { throw error }
            // Paykit refuses to remove an app whose records this wallet's store has. One that was this phone's own and is removed
            // already has nothing left to remove.
            if case WalletError.ApprovalRefused = error, app.standing == .removed, appId == removedAppId(signer.wallet.publicKey) {
                isRemoved = true
            } else {
                Logger.warn("App removal is not finished: \(PaykitWalletService.describe(error))", context: Self.context)
            }
            path = app.appRecordPath
        }
        defer { NotificationCenter.default.post(name: Self.changedNotification, object: nil) }
        do {
            // Each only while the wallet is open, so none starts for the identity after a sign-out or a wipe.
            try await signer.wallet.run { _ in try await endGrants(signer.secretKeyHex, path) }
            if isRemoved {
                try await signer.wallet.run { _ in records.setDisconnected(appId, identity: signer.wallet.publicKey) }
            }
        } catch {
            Logger.warn("App grants did not end: \(String(describing: error).prefix { $0 != "(" })", context: Self.context)
        }
    }

    private func hasEnded(_ app: AppSummaryView, identity: String) -> Bool {
        app.standing == .removed && records.isDisconnected(app.appId, identity: identity)
    }

    private func summaries(_ signer: PaykitAppSigner) async throws -> [AppSummaryView] {
        try await approval.callSigner(signer) { host, identitySecret in
            do {
                return try await host.apps(identitySecret: identitySecret)
            } catch let WalletError.RetryLater(failure) where failure.code() == "dispatch_unavailable" && AdoptedPubkyReference.current == nil {
                // Of `apps` itself, which sends nothing, so it is no server that didn't answer.
                throw UnfinishedStep()
            }
        }
    }
}

/// The signer has a step of its own left, such as a takeover cut short, which only the call that began it finishes. Only for a key of
/// Bitkit's own, whose screen has the button for that call.
private struct UnfinishedStep: Error {}

private extension AppSummaryView {
    /// Only what the user disconnected: an expired app can be renewed under the same App ID, and needs its grants for that.
    var isRevoked: Bool {
        switch standing {
        case .revoking, .removed: true
        case .listed, .unknown: false
        }
    }
}
