import Combine
import Foundation
import Paykit

/// That Pubky Ring removed this app from a pubky it manages. The enrollment marker keeps it beside the App ID that ended, so it
/// outlives a restart and a sign-out, and goes once a new approval replaces the marker.
enum PaykitRingRemoval {
    /// What kept the wallet closed while a removal stands: only a new approval opens it again.
    struct RemovedByRing: Error {}

    /// What Paykit said, for `PaykitWalletService.isRemoved`.
    enum Answer {
        case error(Error)
        case event(WalletEventData)
    }

    /// Posted when a removal is kept, and when a start finds the wallet closed by one.
    static let removedNotification = Notification.Name("PaykitRemovedByRing")

    static var removedPublisher: AnyPublisher<Void, Never> {
        NotificationCenter.default.publisher(for: removedNotification).map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()
    }

    /// Whether Ring removed this app from `pubky` and hasn't approved it again.
    static func stands(for pubky: String?, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()) throws -> Bool {
        guard let pubky, let marker = try store.load() else { return false }
        return marker.isRemoved && PubkyPublicKeyFormat.matches(marker.identity, pubky)
    }

    /// Keeps that the approval of `appId` ended. False when the marker names another approval by now, or the pubky is one made
    /// in Bitkit, which signs for it itself.
    static func keep(
        appId: Data,
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) throws -> Bool {
        guard let adopted, adopted.sourceApp == SharedPubkyKeychain.ringSourceApp, var marker = try store.load(),
              marker.appId == appId, PubkyPublicKeyFormat.matches(marker.identity, adopted.pubky)
        else { return false }
        marker.removedAppId = appId
        try store.save(marker)
        return true
    }

    /// Where the stores of ended approvals stay, each under its App ID, until the wallet is wiped.
    static var endedStorage: URL {
        Env.paykitStorage.deletingLastPathComponent().appendingPathComponent("paykit-removed")
    }

    /// Moves the store of a removed approval out of the way of the next one. Does nothing for any other marker.
    static func setStoreAside(
        of marker: PaykitEnrollmentState?, storage: URL = Env.paykitStorage, ended: URL = endedStorage, fileManager: FileManager = .default
    ) throws {
        guard let marker, marker.isRemoved, let appId = marker.appId, fileManager.fileExists(atPath: storage.path) else { return }
        let target = ended.appendingPathComponent(appId.hex)
        // Set aside already: files written since belong to no approval.
        guard !fileManager.fileExists(atPath: target.path) else { return }
        try fileManager.createDirectory(at: ended, withIntermediateDirectories: true)
        try fileManager.moveItem(at: storage, to: target)
    }
}
