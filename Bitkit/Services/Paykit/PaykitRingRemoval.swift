import Combine
import Foundation

/// That the homeserver refused Bitkit's session of a pubky made in Bitkit that Ring manages. Signing in with the own key would take
/// that back, so only Ring's new approval does, or `forget`. The enrollment marker keeps it, and `PaykitRingNote` for when that is
/// dropped. It counts only while Ring manages the pubky. The pubky stays signed in, without a session.
enum PaykitSessionRefusal {
    /// What keeps the own key from signing in while it stands.
    struct Refused: Error {}

    /// What keeps the own key waiting while the keychain doesn't give out the key, the note or the marker and Ring may manage the pubky.
    /// It passes, so the next start or retry asks again.
    struct Unread: Error {}

    /// What is known of who manages `pubky`, made in Bitkit. Where the keychain doesn't give out the note or the marker, throws `Unread`
    /// while Ring has the pubky, and is nil otherwise, so nobody without Ring is locked out. One that can't be decoded reads the same
    /// every time, so it counts as none and nobody waits for it.
    static func knowledge(
        of pubky: String,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore(),
        ringPubkys: () throws -> [String] = SharedPubkyKeychain.readRingIdentities
    ) async throws -> PaykitRingKnowledge? {
        do {
            return try PaykitRingKnowledge.of(pubky, store: store, note: PaykitRingNote.kept, damagedCountsAsNone: true)
        } catch {
            Logger.warn("Who manages the pubky can't be read: \(error)", context: "PaykitSessionRefusal")
        }
        // What Ring shared stays after it is deleted.
        guard await PaykitRingLink.isInstalled() else { return nil }
        // Records that can't be read don't say that Ring lacks the pubky.
        if let listed = try? ringPubkys(), !listed.contains(where: { PubkyPublicKeyFormat.matches($0, pubky) }) {
            return nil
        }
        throw Unread()
    }

    /// Whether only Ring's approval brings a session for `pubky` now.
    static func stands(
        for pubky: String?,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore(),
        storedKey: @escaping @Sendable () -> String? = { try? Keychain.loadString(key: .pubkySecretKey) },
        ringPubkys: () throws -> [String] = SharedPubkyKeychain.readRingIdentities
    ) async throws -> Bool {
        guard let pubky, let known = try await knowledge(of: pubky, store: store, ringPubkys: ringPubkys),
              PubkyProfileManager.isOwnPubky(pubky, adopted: nil, storedKey: storedKey)
        else { return false }
        return await stands(for: pubky, known: known, ringPubkys: ringPubkys)
    }

    /// As `stands(for:)` of the own pubky, by what was already read: a later read that fails would count as Ring gone.
    static func stands(for pubky: String, known: PaykitRingKnowledge, ringPubkys: () throws -> [String]) async -> Bool {
        // Once Ring approved again, nothing waits, whether or not its records can be read.
        guard known.isSessionRefused, known.waitsForRing else { return false }
        let listed: [String]
        do {
            listed = try ringPubkys()
        } catch {
            // Nothing says that Ring is gone, so the own key waits.
            Logger.warn("Pubky Ring's records can't be read: \(error)", context: "PaykitSessionRefusal")
            return true
        }
        return await isManagedByRing(pubky, known: known, listed: listed)
    }

    /// Whether Ring manages `pubky`, made in Bitkit, by what was already read.
    static func isManagedByRing(_ pubky: String, known: PaykitRingKnowledge, listed: [String]) async -> Bool {
        guard known.isSignedElsewhere, listed.contains(where: { PubkyPublicKeyFormat.matches($0, pubky) }) else { return false }
        return await PaykitRingLink.isInstalled()
    }

    /// The pubky made in Bitkit that is signed in without a session: it was refused and none took its place yet. Nil otherwise.
    static func waitingPubky() async -> String? {
        notedOwnPubky()
    }

    private static func notedOwnPubky() -> String? {
        guard let pubky = try? ownPubky(), isNoted(for: pubky) else { return nil }
        return pubky
    }

    /// The pubky made in Bitkit that is signed in. Throws where the keychain doesn't give its key out, which isn't the same as none.
    private static func ownPubky(
        loadKey: (KeychainEntryType) throws -> String? = { try Keychain.loadString(key: $0) }
    ) throws -> String? {
        guard AdoptedPubkyReference.current == nil, let secretKeyHex = try loadKey(.pubkySecretKey), !secretKeyHex.isEmpty else { return nil }
        return try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
    }

    /// Whether the session of `pubky` was refused and none took its place yet.
    static func isNoted(for pubky: String, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()) -> Bool {
        (try? PaykitRingKnowledge.of(pubky, store: store))?.isSessionRefused == true
    }

    /// As `isNoted`, but it throws where the keychain doesn't give out the note or the marker, which isn't the same as no. One that can't be
    /// decoded reads the same every time, so it counts as none.
    static func knownRefusal(of pubky: String, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()) throws -> Bool {
        try PaykitRingKnowledge.of(pubky, store: store, note: PaykitRingNote.kept, damagedCountsAsNone: true).isSessionRefused
    }

    /// Posted once a refusal is noted, so that what is on screen asks again whether Ring is needed.
    static let notedNotification = Notification.Name("PaykitSessionRefused")

    /// One publisher for all, as `PaykitRingRemoval.removedPublisher`.
    static let notedPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: notedNotification)
        .map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()

    /// `isNoted` of the pubky made in Bitkit that is signed in. While it is, nothing happens by the own key, and neither while the key, the
    /// note or the marker can't be read, as waiting costs nothing.
    static func isNotedForOwnPubky(
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore(),
        loadKey: (KeychainEntryType) throws -> String? = { try Keychain.loadString(key: $0) }
    ) -> Bool {
        do {
            guard let pubky = try ownPubky(loadKey: loadKey) else { return false }
            return try knownRefusal(of: pubky, store: store)
        } catch {
            return true
        }
    }

    /// Keeps that the session of `pubky` was refused, by default that of the pubky the marker names.
    static func note(of pubky: String? = nil, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()) throws {
        // Also where only one of the two could keep it.
        defer { NotificationCenter.default.post(name: notedNotification, object: nil) }
        try store.changing {
            // A damaged marker keeps nothing, so the note alone has to.
            let kept = try store.loadUndamaged()
            guard let pubky = pubky ?? kept?.identity else { return }
            // First, and its failure is told: without it nothing may be given up.
            let noted = Result {
                try PaykitRingNote.save(pubky) {
                    $0.isSignedElsewhere = true
                    $0.isSessionRefused = true
                }
            }
            // The marker keeps it, too, when the note can't.
            if var marker = kept, PubkyPublicKeyFormat.matches(marker.identity, pubky) {
                marker.isSessionRefused = true
                // Paykit's answer that another installation signs may only be in memory.
                marker.isSignedElsewhere = true
                marker.isApprovedSinceRefusal = nil
                try store.save(marker)
            }
            try noted.get()
        }
    }

    /// As `forget`, for what is kept of `pubky` alone. It throws where that can't be read or saved; a damaged entry keeps nothing.
    static func forgetLeftover(of pubky: String, store: PaykitEnrollmentStateStore) throws {
        try store.changing {
            if let note = try PaykitRingNote.kept(), PubkyPublicKeyFormat.matches(note.pubky, pubky), note.isSessionRefused {
                try PaykitRingNote.save(pubky) { $0.isSessionRefused = false }
            }
            guard var marker = try store.loadUndamaged(), PubkyPublicKeyFormat.matches(marker.identity, pubky),
                  marker.isSessionRefused != nil
            else { return }
            marker.isSessionRefused = nil
            marker.isApprovedSinceRefusal = nil
            try store.save(marker)
        }
    }

    /// The own key counts again: a new session is there, the pubky left this phone, or Bitkit manages it again.
    static func forget(store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()) {
        do {
            try store.changing {
                PaykitRingNote.forget(\.isSessionRefused)
                guard var marker = try store.load(), marker.isSessionRefused != nil else { return }
                marker.isSessionRefused = nil
                marker.isApprovedSinceRefusal = nil
                try store.save(marker)
            }
        } catch {
            Logger.warn("Refused Pubky session not forgotten: \(error)", context: "PaykitSessionRefusal")
        }
    }
}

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
    /// pubky, as far as this phone knows, and Bitkit has no app for it. One it has goes on, also after a sign-out and whoever approved it.
    static func needsApproval(
        for pubky: String, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) throws -> Bool {
        guard let marker = try store.load(), PubkyPublicKeyFormat.matches(marker.identity, pubky) else { return false }
        return marker.isRemoved || marker.isManagedByRing && !marker.hasApp
    }

    /// Keeps that the approval of `appId` ended, without the session Ring granted with it. False when the marker names another
    /// approval by now, or the pubky is one made in Bitkit, which signs for it itself.
    static func keep(
        appId: Data,
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) throws -> Bool {
        try store.changing {
            guard let adopted, adopted.sourceApp == SharedPubkyKeychain.ringSourceApp, var marker = try store.load(),
                  marker.appId == appId, PubkyPublicKeyFormat.matches(marker.identity, adopted.pubky)
            else { return false }
            marker.removedAppId = appId
            marker.forgetRingSession()
            try store.save(marker)
            return true
        }
    }

    /// Keeps that Ring took back Bitkit's access to a pubky it had approved no app of Bitkit for. False when the marker names one by now,
    /// or another pubky, or when Ring doesn't manage it.
    static func keepWithoutApp(
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) throws -> Bool {
        try store.changing {
            guard let adopted, adopted.sourceApp == SharedPubkyKeychain.ringSourceApp, var marker = try store.load(),
                  marker.appId == nil, marker.isManagedByRing, PubkyPublicKeyFormat.matches(marker.identity, adopted.pubky)
            else { return false }
            marker.wasRefusedWithoutApp = true
            try store.save(marker)
            return true
        }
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

    /// Whether Bitkit keeps something beside the store, as an app of the pubky was here before.
    static func hasOwnFiles(in storage: URL = Env.paykitStorage) -> Bool {
        ownFiles.contains { FileManager.default.fileExists(atPath: storage.appendingPathComponent($0).path) }
    }

    /// Whether the store of the app `marker` names was moved to where it stays, as for the next app of its pubky.
    static func isSetAside(_ marker: PaykitEnrollmentState?) -> Bool {
        guard let appId = marker?.appId else { return false }
        return FileManager.default.fileExists(atPath: endedStorage.appendingPathComponent(appId.hex).path)
    }

    /// Moves the store of the app `marker` names out of the way of the one in `next`. An app of the same pubky goes on with a copy of
    /// Bitkit's own files, whatever ended the one before it. For any other, only the store of a removed approval is kept.
    static func setStoreAside(
        of marker: PaykitEnrollmentState?, for next: (identity: String?, storage: URL)? = nil, storage: URL = Env.paykitStorage,
        ended: URL = endedStorage, fileManager: FileManager = .default
    ) throws {
        guard let marker else { return }
        let next = next.flatMap { PubkyPublicKeyFormat.matches(marker.identity, $0.identity) ? $0.storage : nil }
        guard next != nil || marker.isRemoved && marker.appId != nil else { return }
        let old = ended.appendingPathComponent((marker.appId ?? marker.reference).hex)
        // Then files written since belong to no approval.
        let isSetAside = fileManager.fileExists(atPath: old.path)
        // Copied before anything moves, so where that fails, as on a full disk, the app still has its store.
        let copy = next?.path == storage.path ? ended.appendingPathComponent("next") : next
        if let copy {
            // One that a call cut short left can be another pubky's.
            if copy != next, fileManager.fileExists(atPath: copy.path) {
                try fileManager.removeItem(at: copy)
            }
            // Of an app whose store can't be read, unless that is done.
            try PaykitUnreadableStore.setAside(for: marker, storage: storage, ended: ended)
            try PaykitUnreadableStore.handOn(from: isSetAside ? old : storage, to: copy, replacesCopies: true)
        }
        if !isSetAside, fileManager.fileExists(atPath: storage.path) {
            try fileManager.createDirectory(at: ended, withIntermediateDirectories: true)
            try fileManager.moveItem(at: storage, to: old)
        }
        if let copy, let next, copy != next {
            if fileManager.fileExists(atPath: next.path) {
                try fileManager.removeItem(at: next)
            }
            try fileManager.moveItem(at: copy, to: next)
        }
    }
}
