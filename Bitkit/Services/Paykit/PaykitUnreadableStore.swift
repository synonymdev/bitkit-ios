import Foundation
import os
import Paykit

/// A store of Paykit's that never opens again: its database is damaged, or another version of Paykit wrote it in a way this one
/// doesn't read. Bitkit then goes on by itself as after a reinstall, and keeps the old store until the wallet is wiped.
///
/// Whatever can pass counts for nothing, however often it comes: a store in use, files or a keychain still locked, a full disk, no
/// connection. Only opening the wallet's own app tells, and only when it says the same twice in a row.
enum PaykitUnreadableStore {
    private static let context = "PaykitUnreadableStore"

    /// What opening the wallet's app found. An enrollment or a restore can fail with the same error over something else.
    struct Unreadable: Error {
        let cause: Error
    }

    private static func isFinal(_ error: Error) -> Bool {
        switch error {
        case WalletError.Storage(failure: .Corrupt), StorageError.Corrupt: true
        default: false
        }
    }

    static func opening<Wallet>(_ open: () async throws -> Wallet) async throws -> Wallet {
        do {
            return try await open()
        } catch where isFinal(error) {
            throw Unreadable(cause: error)
        }
    }

    static func store(in directory: URL) throws -> PaykitWalletStore {
        do {
            return try PaykitWalletStore(directory: directory)
        } catch where isFinal(error) {
            throw Unreadable(cause: error)
        }
    }

    /// Whether a store made way since the app started.
    static let hasReplaced = OSAllocatedUnfairLock(initialState: false)

    /// Opens the wallet, and at once a second time when its store can't be read. When that says the same, `marker` names an app to
    /// come in its place, which `open` then opens. `leaving` gets the old marker.
    ///
    /// Only once in each start of the app: with a store that breaks every time, every opening would enroll one more app.
    static func replacing<Wallet>(
        marker: PaykitEnrollmentStateStore, hasReplaced: OSAllocatedUnfairLock<Bool> = Self.hasReplaced,
        leaving: (PaykitEnrollmentState) -> Void = { _ in }, _ open: () async throws -> Wallet?
    ) async throws -> Wallet? {
        do {
            do {
                return try await open()
            } catch is Unreadable {
                return try await open()
            }
        } catch let unreadable as Unreadable {
            guard let old = try replace(marker, hasReplaced) else { throw unreadable.cause }
            Logger.warn(
                "Paykit's store can't be read, tried twice, and is set aside: \(PaykitWalletService.describe(unreadable.cause))", context: context
            )
            leaving(old)
        }
        do {
            return try await open()
        } catch let unreadable as Unreadable {
            throw unreadable.cause
        }
    }

    /// Answers with the marker it replaced. Nil when it names no app or one that Pubky Ring removed, and when `hasReplaced`.
    private static func replace(
        _ marker: PaykitEnrollmentStateStore, _ hasReplaced: OSAllocatedUnfairLock<Bool>
    ) throws -> PaykitEnrollmentState? {
        try marker.changing {
            guard let old = try marker.load(), let appId = old.appId, !old.isRemoved, !hasReplaced.withLock({ $0 }),
                  let identity = old.identity, let scopes = old.scopes
            else { return nil }
            var next = try PaykitEnrollmentState.fresh(identity: identity, scopes: scopes)
            next.replaced = .init(reference: old.reference, appId: appId)
            next.isSignedElsewhere = old.isManagedByRing ? true : nil
            // Before the store moves, so an app that is closed meanwhile goes on with it at its next start.
            try marker.save(next)
            hasReplaced.withLock { $0 = true }
            return old
        }
    }

    /// Whether `setAside` began, so nothing opens the store any more.
    static func isSetAside(for state: PaykitEnrollmentState) -> Bool {
        guard let replaced = state.replaced else { return false }
        return FileManager.default.fileExists(atPath: PaykitRingRemoval.endedStorage.appendingPathComponent(replaced.reference.hex).path)
    }

    /// Moves the store of the app that `state` replaces to where it is kept, and copies what Bitkit itself keeps beside it back.
    /// Goes on wherever an earlier call was cut short.
    static func setAside(
        for state: PaykitEnrollmentState?, storage: URL = Env.paykitStorage, ended: URL = PaykitRingRemoval.endedStorage
    ) throws {
        guard let replaced = state?.replaced else { return }
        let fileManager = FileManager.default
        let old = ended.appendingPathComponent(replaced.reference.hex)
        if !fileManager.fileExists(atPath: old.path), fileManager.fileExists(atPath: storage.path) {
            try fileManager.createDirectory(at: ended, withIntermediateDirectories: true)
            try fileManager.moveItem(at: storage, to: old)
        }
        try handOn(from: old, to: storage, also: [PaykitWalletStore.lastBackupUrl(in: storage).lastPathComponent])
    }

    /// Copies what Bitkit itself keeps beside the store in `old` to that of the pubky's next app, so a payment made before is still known,
    /// and one that wasn't finished stays one to check. A file that is there already stays, unless `replacesCopies` and `old` has it too:
    /// where the new app has not opened yet, it can only be one that a call cut short left.
    static func handOn(from old: URL, to next: URL, also files: [String] = [], replacesCopies: Bool = false) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: next, withIntermediateDirectories: true)
        for file in PaykitRingRemoval.ownFiles + files {
            let (source, copy) = (old.appendingPathComponent(file), next.appendingPathComponent(file))
            guard fileManager.fileExists(atPath: source.path) else { continue }
            if fileManager.fileExists(atPath: copy.path) {
                guard replacesCopies else { continue }
                try fileManager.removeItem(at: copy)
            }
            try fileManager.copyItem(at: source, to: copy)
        }
        try keepUnfinishedPayments(in: next)
    }

    /// Paykit knows nothing of the old app's payments and can list their requests as open again. So a payment whose end Paykit never
    /// told keeps its request from being paid once more, like any payment to check. One told as paid does too, as its report can still
    /// have waited to go out. The user knows of that one, so it names no activity.
    private static func keepUnfinishedPayments(in storage: URL) throws {
        func url(_ live: URL) -> URL {
            storage.appendingPathComponent(live.lastPathComponent)
        }
        let checks = PaykitPaymentChecks(url: url(PaykitPaymentChecks.live.url))
        do {
            let told = try PaykitOutcomeLedgerFile(url: url(PaykitOutcomeLedgerFile.live.url)).load()
            let checked = try Set(checks.stored().map(\.attemptId))
            for attempt in try PaykitMethodJournalFile(url: url(PaykitMethodJournalFile.live.url)).load() {
                let outcome = told[attempt.attemptId] ?? .open
                guard attempt.state != .failed, attempt.state == .paid || [.open, .paid].contains(outcome), !checked.contains(attempt.attemptId),
                      let paid = attempt.paysFor.flatMap(PaykitIncomingRequest.ID.paid(journalKey:))
                else { continue }
                try checks.save(PaykitPaymentCheck(
                    attemptId: attempt.attemptId, requestHash: paid.requestHash, periodStart: paid.periodStart,
                    activity: outcome == .paid ? nil : PaykitAppOutcomeEffects.activity(attempt)
                ))
            }
        } catch let error as DecodingError {
            // It can't be read later either, and must not keep the wallet closed.
            Logger.error("The payments of a store that was set aside can't be read: \(type(of: error))", context: context)
        }
    }

    /// What of the wallet backup comes in the place of `replaced`, or nil for a new app. Another phone that goes on with the same app
    /// keeps it, unless the user asked for this phone: that one paused this phone, which only the old store knew.
    static func backup(
        _ stored: PaykitStoreBackup.Store?, for replaced: PaykitEnrollmentState.ReplacedApp, usesThisPhone: Bool,
        isLast: (PaykitStoreBackup.Store) -> Bool
    ) throws -> PaykitStoreBackup.Store? {
        guard let stored, stored.appId == replaced.appId.hex else { return nil }
        guard usesThisPhone || isLast(stored) else { throw PaykitRequestsError.walletPaused }
        return stored
    }
}
