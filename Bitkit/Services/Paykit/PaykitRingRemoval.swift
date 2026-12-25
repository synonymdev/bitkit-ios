import Combine
import Foundation

/// That Pubky Ring removed this app from a pubky it manages, or took back its access to that. The enrollment marker keeps it beside the
/// App ID that ended, so it outlives a restart and a sign-out, and goes once a new approval replaces the marker.
enum PaykitRingRemoval {
    /// What kept the wallet closed while a removal stands: only a new approval opens it again.
    struct RemovedByRing: Error {}

    /// Posted when a removal is kept, and when a start finds the wallet closed by one.
    static let removedNotification = Notification.Name("PaykitRemovedByRing")

    /// One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let removedPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: removedNotification)
        .map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()

    /// Whether Ring removed this app from `pubky` and hasn't approved it again.
    static func stands(for pubky: String?, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()) throws -> Bool {
        guard let pubky, let marker = try store.load() else { return false }
        return marker.isRemoved && PubkyPublicKeyFormat.matches(marker.identity, pubky)
    }

    /// Whether signing in with `pubky` takes Ring's approval first, so the key Ring shares isn't used: a removal stands, or Ring manages the
    /// pubky, as far as this phone knows, and approved no app of Bitkit for it. One it approved goes on, also after a sign-out.
    static func needsApproval(
        for pubky: String, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) throws -> Bool {
        guard let marker = try store.load(), PubkyPublicKeyFormat.matches(marker.identity, pubky) else { return false }
        return marker.isRemoved || marker.isManagedByRing && !marker.isRingApproved
    }

    /// Keeps that the approval of `appId` ended, without the session Ring granted with it. False when the marker names another
    /// approval by now, or the pubky is one made in Bitkit, which signs for it itself.
    static func keep(
        appId: Data,
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) throws -> Bool {
        guard let adopted, adopted.sourceApp == SharedPubkyKeychain.ringSourceApp, var marker = try store.load(),
              marker.appId == appId, PubkyPublicKeyFormat.matches(marker.identity, adopted.pubky)
        else { return false }
        marker.removedAppId = appId
        marker.forgetRingSession()
        try store.save(marker)
        return true
    }

    /// Keeps that Ring took back Bitkit's access to a pubky it had approved no app of Bitkit for. False when the marker names one by now,
    /// or another pubky, or when Ring doesn't manage it.
    static func keepWithoutApp(
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) throws -> Bool {
        guard let adopted, adopted.sourceApp == SharedPubkyKeychain.ringSourceApp, var marker = try store.load(),
              marker.appId == nil, marker.isManagedByRing, PubkyPublicKeyFormat.matches(marker.identity, adopted.pubky)
        else { return false }
        marker.wasRefusedWithoutApp = true
        try store.save(marker)
        return true
    }

    /// Where the stores of ended approvals stay, each under its App ID, until the wallet is wiped.
    static var endedStorage: URL {
        Env.paykitStorage.deletingLastPathComponent().appendingPathComponent("paykit-removed")
    }

    /// What Bitkit itself keeps beside the store: its payments by attempt ID, the requests it sent, which requests are left to the
    /// user, and which Allowances the user isn't told about yet. The next approval goes on with them, so a payment made before the
    /// removal is still known, and a request left to the user isn't paid automatically.
    static var ownFiles: [String] {
        [
            PaykitMethodJournalFile.live.url, PaykitOutcomeLedgerFile.live.url, PaykitPaymentChecks.live.url,
            PaykitSentRequestFile.live.url, PaykitStateFile<PaykitAutomaticPaymentState>.live.url, PaykitStateFile<PaykitAllowanceState>.live.url,
        ].map(\.lastPathComponent)
    }

    /// Moves the store of a removed approval out of the way of the one in `next`, which gets a copy of Bitkit's own files when it
    /// is of the same pubky. Does nothing for any other marker.
    static func setStoreAside(
        of marker: PaykitEnrollmentState?, for next: (identity: String?, storage: URL)? = nil, storage: URL = Env.paykitStorage,
        ended: URL = endedStorage, fileManager: FileManager = .default
    ) throws {
        guard let marker, marker.isRemoved, let appId = marker.appId, fileManager.fileExists(atPath: storage.path) else { return }
        let target = ended.appendingPathComponent(appId.hex)
        // Set aside already: files written since belong to no approval.
        guard !fileManager.fileExists(atPath: target.path) else { return }
        if let next, PubkyPublicKeyFormat.matches(marker.identity, next.identity) {
            for file in ownFiles {
                let (source, copy) = (storage.appendingPathComponent(file), next.storage.appendingPathComponent(file))
                guard fileManager.fileExists(atPath: source.path), !fileManager.fileExists(atPath: copy.path) else { continue }
                try fileManager.copyItem(at: source, to: copy)
            }
        }
        try fileManager.createDirectory(at: ended, withIntermediateDirectories: true)
        try fileManager.moveItem(at: storage, to: target)
    }
}
