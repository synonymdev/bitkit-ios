import Foundation
import VssRustClientFfi

// The parts of the index import that need no open wallet. `OnchainWalletService.importLdkIndexes` applies what is read
// here. This file stays out of the notification extension target like the service.

/// What ldk-node's wallet data in VSS says about one account's addresses.
enum OnchainLdkIndexState: Equatable, Sendable {
    /// The stored value was read. `receiveIndex` is the last receive index ldk-node revealed, the index itself and
    /// not the next one, and `nil` when it revealed none. `unidentifiedIndex` is the last index of a keychain that is
    /// neither receive nor change. ldk-node writes no such entry; one that is there counts as a receive index,
    /// because too many revealed addresses are safe and too few are not.
    case read(receiveIndex: UInt32?, unidentifiedIndex: UInt32?)
    /// The store has no value for the account. Every account of a store ldk-node never wrote to is absent, and so is
    /// every account in a store that is not this wallet's.
    case absent
    /// The account's value cannot be decrypted or decoded, and never will. Only this account: the others keep what
    /// was read. `reason` is the client's text for the log and is not matched.
    case unreadable(reason: String)
}

/// How far ldk-node went on one account's receive addresses, read from the wallet data it keeps in VSS.
struct OnchainLdkRevealIndex: Equatable, Sendable {
    /// The account as ldk-node names its storage, see `OnchainAccount.ldkStorageSuffix`.
    let storageSuffix: String
    let state: OnchainLdkIndexState
    /// It revealed a change address.
    var hasChangeIndex = false

    init(storageSuffix: String, state: OnchainLdkIndexState) {
        self.storageSuffix = storageSuffix
        self.state = state
    }

    init(storageSuffix: String, receiveIndex: UInt32?, unidentifiedIndex: UInt32?) {
        self.init(storageSuffix: storageSuffix, state: .read(receiveIndex: receiveIndex, unidentifiedIndex: unidentifiedIndex))
    }

    /// The index the account's receive addresses are revealed to. The change index is not needed: bitkit-core picks
    /// the lowest change address no transaction pays, and a scan finds the paid ones.
    var revealIndex: UInt32? {
        storedIndexes?.max()
    }

    /// The account revealed no address of either keychain.
    var isUnused: Bool {
        storedIndexes?.isEmpty == true && !hasChangeIndex
    }

    /// The indexes that count as receive indexes. Empty when the account revealed nothing or is absent, and `nil`
    /// when what it revealed cannot be known.
    var storedIndexes: [UInt32]? {
        switch state {
        case let .read(receiveIndex, unidentifiedIndex): [receiveIndex, unidentifiedIndex].compactMap { $0 }
        case .absent: []
        case .unreadable: nil
        }
    }
}

/// Reads what ldk-node stored for the accounts named by `storageSuffixes`, for the wallet of `mnemonic`, which is the
/// app's wallet number `walletIndex`. It writes nothing. The answer has one entry for each suffix. Every failure of
/// the whole read throws, and can pass: no connection, a rejected login, a server error, a wrong mnemonic, a reply
/// of the server for another key.
typealias OnchainLdkIndexReader = @Sendable (
    _ walletIndex: Int, _ storageSuffixes: [String], _ mnemonic: String, _ passphrase: String?
) async throws -> [OnchainLdkRevealIndex]

enum OnchainLdkImportError: Error, Equatable {
    /// No answer within `OnchainWalletEnvironment.ldkImportTimeout`.
    case timedOut
    /// The answer names an account that was not asked for, or one account twice.
    case unexpectedAnswer
    /// Every account is absent: the store holds nothing of ldk-node. A store that was never written and a store
    /// that is not this wallet's look the same.
    case emptyStore
    /// The app reads ldk-node's store of wallet 0 only.
    case unsupportedWallet
    /// The stored seed is not the one the wallet was opened with. It passes when the wallet is opened again.
    case seedChanged

    /// True for an answer that will be the same at every later try. Such an answer does not keep the import
    /// pending: the recovery scan stands in for it.
    var isFinal: Bool {
        self != .timedOut && self != .seedChanged
    }
}

extension OnchainAccount {
    /// The secondary namespace ldk-node keeps the account's wallet data under: the address type for account 0, and
    /// `<type>_<n>` for account `n` from 1 (ldk-node `src/config.rs`).
    var ldkStorageSuffix: String {
        let type = switch addressType {
        case .legacy: "legacy"
        case .nestedSegwit: "nested_segwit"
        case .nativeSegwit: "native_segwit"
        case .taproot: "taproot"
        }
        return accountIndex == 0 ? type : "\(type)_\(accountIndex)"
    }
}

enum OnchainLdkIndexImport {
    /// Account 0 of every address type, loaded or not: a type the user turned off may have handed out addresses.
    ///
    /// They are asked for at every read, also when they were imported before. Native segwit has to be: a wallet from
    /// before ldk-node had address types keeps its index under a key the reader only looks at for that account. And
    /// with all four an answer without any account says the same about the store whichever account is still pending.
    static let mainAccounts = [AddressType.nativeSegwit, .taproot, .nestedSegwit, .legacy].map { OnchainAccount(addressType: $0) }

    /// The suffixes to ask for `accounts`, each once.
    static func storageSuffixes(_ accounts: [OnchainAccount]) -> [String] {
        var suffixes: [String] = []
        for account in mainAccounts + accounts where !suffixes.contains(account.ldkStorageSuffix) {
            suffixes.append(account.ldkStorageSuffix)
        }
        return suffixes
    }

    /// The answer by suffix. An answer that does not have each suffix that was asked for exactly once, or that has
    /// another one, is not understood and nothing of it is used.
    static func bySuffix(_ answer: [OnchainLdkRevealIndex], asked: [String]) throws -> [String: OnchainLdkRevealIndex] {
        var bySuffix: [String: OnchainLdkRevealIndex] = [:]
        for index in answer {
            guard asked.contains(index.storageSuffix), bySuffix.updateValue(index, forKey: index.storageSuffix) == nil else {
                throw OnchainLdkImportError.unexpectedAnswer
            }
        }
        guard bySuffix.count == Set(asked).count else { throw OnchainLdkImportError.unexpectedAnswer }
        return bySuffix
    }

    /// The reader of the app: the LDK client of `VssBackupClient`, which logs in without a node.
    static let liveReader: OnchainLdkIndexReader = { walletIndex, storageSuffixes, mnemonic, passphrase in
        // The client's LDK store is the one of wallet 0
        guard walletIndex == 0 else { throw OnchainLdkImportError.unsupportedWallet }
        let answer = try await VssBackupClient.shared.ldkOnchainRevealIndexes(
            storageSuffixes: storageSuffixes, mnemonic: mnemonic, passphrase: passphrase
        )
        return OnchainLdkIndexImport.entries(answer)
    }

    /// The client's answer in the app's own type, one to one. The client answers one record for each suffix; whether
    /// it did is checked by `bySuffix`. Of the change index only its presence is taken over, see
    /// `OnchainLdkRevealIndex.revealIndex`.
    static func entries(_ answer: [LdkOnchainRevealIndex]) -> [OnchainLdkRevealIndex] {
        answer.map { record in
            let state: OnchainLdkIndexState = switch record.state {
            case let .read(receiveIndex, _, unidentifiedIndex): .read(receiveIndex: receiveIndex, unidentifiedIndex: unidentifiedIndex)
            case .absent: .absent
            case let .unreadable(reason): .unreadable(reason: reason)
            }
            var entry = OnchainLdkRevealIndex(storageSuffix: record.storageSuffix, state: state)
            if case .read(_, .some, _) = record.state {
                entry.hasChangeIndex = true
            }
            return entry
        }
    }

    /// Whether ldk-node left files for this wallet on the device. Only ldk-node writes to that directory, and a wallet
    /// wipe removes it.
    static func ldkNodeLeftFiles(walletIndex: Int) -> Bool {
        ldkNodeLeftFiles(in: Env.ldkStorage(walletIndex: walletIndex))
    }

    static func ldkNodeLeftFiles(in directory: URL) -> Bool {
        do {
            return try !FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch {
            // A directory that cannot be read is not a sign that ldk-node never ran
            return true
        }
    }

    /// Runs `operation` and stops waiting for it after `seconds`. The calls behind the reader do not end early when
    /// their task is cancelled, so the operation is left to finish on its own and its late answer is dropped.
    static func withDeadline<T: Sendable>(_ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let race = Race<T>()
        let work = Task {
            do {
                try await race.finish(.success(operation()))
            } catch {
                race.finish(.failure(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64((seconds.isFinite ? min(max(seconds, 0), 3600) : 3600) * 1_000_000_000))
            race.finish(.failure(OnchainLdkImportError.timedOut))
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        return try await withTaskCancellationHandler {
            try await race.value()
        } onCancel: {
            // A caller that is cancelled does not wait for the deadline
            race.finish(.failure(CancellationError()))
        }
    }

    /// The first result wins.
    private final class Race<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<T, Error>?
        private var waiter: CheckedContinuation<T, Error>?

        func finish(_ result: Result<T, Error>) {
            lock.lock()
            guard self.result == nil else { return lock.unlock() }
            self.result = result
            let waiter = waiter
            self.waiter = nil
            lock.unlock()
            waiter?.resume(with: result)
        }

        func value() async throws -> T {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let result {
                    lock.unlock()
                    continuation.resume(with: result)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        }
    }
}
