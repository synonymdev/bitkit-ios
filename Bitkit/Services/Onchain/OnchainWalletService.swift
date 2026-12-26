import BitkitCore
import CryptoKit
import Foundation

// This file must stay out of the notification extension target. Only one process may open a wallet store: a second
// one would hand out the same addresses and overwrite the first one's indexes.

/// The on-chain wallet of bitkit-core. It owns the one open wallet object and nothing else holds it.
///
/// Wallet calls are not queued: bitkit-core runs them side by side and lets balance, address and quote calls through
/// while a sync is on the network. An actor only guards the fields below, and every call into the wallet suspends, so
/// the actor is free while it runs. The three places that do take turns say why.
///
/// A store that was lost is replaced by a new one, revealed up to the floors of `OnchainRevealFloorStore`. The lost
/// store may have known payments above a floor, because a sync reveals up to each payment it finds. So an account of
/// such a wallet hands out no address until a full scan has covered it, and what says so is kept outside the store.
actor OnchainWalletService: OnchainBackend {
    static let shared = OnchainWalletService()

    private static let context = "OnchainWalletService"

    /// One open, and one more after each of: a deleted corrupt store, a store in use, accounts left out.
    private static let maxOpenAttempts = 4

    /// The stop gap of a full scan in bitkit-core when none is given.
    static let defaultStopGap: UInt32 = 20

    /// The highest index `revealReceiveAddresses` takes. bitkit-core derives every revealed address again at each open
    /// (about 10 s for 100,000), so an index beyond what a wallet can have reached would slow every later open.
    static let maxRevealIndex: UInt32 = 100_000

    /// The highest index a derivation path has. A floor above it was not written by this app.
    static let maxIndex = UInt32(Int32.max)

    private let core: OnchainWalletCore
    private let environment: OnchainWalletEnvironment
    private let floorStore: OnchainRevealFloorStore

    /// Opening, stopping, wiping, handing out an address and writing to the floor record take turns. A store may
    /// have one open wallet only, and an open beside a stop or another open could leave two, or delete a store that a
    /// wallet still writes to. An address is handed out together with its floor, and a store is replaced together with
    /// the note that its accounts owe a scan, so neither can fall between the two halves of the other. None of these
    /// calls waits for the network.
    private let storeTurn = OnchainTurnGate()

    /// The owed scan that runs. Syncs that find a scan owed meanwhile wait for it and get its result, also when it
    /// fails. bitkit-core does not join full scans.
    private var owedScan: (wallet: any OnchainWalletHandle, task: Task<Void, Error>)?

    /// A server change is "set, sync, set back on failure". Two at once could each set the other's server back and
    /// leave the wallet on a server the settings do not name.
    private let serverChange = OnchainTurnGate()

    private var opened: OpenedWallet?

    /// Wallets whose stop failed. They may still hold their store, so they are stopped again when a store is in use.
    private var unstopped: [any OnchainWalletHandle] = []

    init(
        core: OnchainWalletCore = .live(),
        environment: OnchainWalletEnvironment = .live,
        floorStore: OnchainRevealFloorStore = OnchainRevealFloorStore()
    ) {
        self.core = core
        self.environment = environment
        self.floorStore = floorStore
    }

    // MARK: - Lifecycle

    /// Opens the wallet of `walletIndex` from its store, without a network call, after stopping the one that is open.
    ///
    /// A corrupt store is replaced. No other failure deletes a store. Watch-only accounts that do not load are left
    /// out and reported, so that they cannot keep the wallet closed. A store of another seed or network is an error
    /// and stays where it is.
    ///
    /// `requiredGap` is for a seed that was used before this store existed, a restored one or one that ldk-node ran:
    /// no account hands out an address until a full scan with this stop gap has covered it. `nil` is for a wallet that
    /// is new. The gap is kept until the wallet is wiped, so a later `nil` does not lower it. bitkit-core takes 1 to
    /// 1000, and other values are brought into that range.
    func open(walletIndex: Int, requiredGap: UInt32?) async throws -> OnchainWalletOpenResult {
        let requestedGap = requiredGap.map(OnchainWalletFloors.clamped)
        return try await storeTurn.withTurn { try await openLocked(walletIndex: walletIndex, requestedGap: requestedGap) }
    }

    /// Stops the open wallet, if any. After it every wallet call fails until `open`.
    func stop() async throws {
        try await storeTurn.withTurn { try await stopLocked() }
    }

    /// Stops the wallet of `walletIndex` if it is open, then deletes its store and its floor record. A wipe that
    /// failed part of the way can be called again.
    func wipe(walletIndex: Int) async throws {
        try await storeTurn.withTurn {
            if opened?.walletIndex == walletIndex {
                try await stopLocked()
            }
            // A wallet whose stop failed may still hold the store, which then could never be deleted
            await stopUnstopped()
            try await core.deleteStore(environment.storeUrl(walletIndex).path)
            // Whatever the record holds, also one that cannot be read. When this fails the record is one whose
            // store is gone: the same seed then owes the recovery scan, and the next wipe removes it.
            try floorStore.remove(walletIndex: walletIndex)
        }
        Logger.info("Wiped on-chain wallet \(walletIndex)", context: Self.context)
    }

    // MARK: - Sync

    /// Brings the store up to date with the Electrum server. A call made while a sync runs joins it. While a loaded
    /// account owes a scan, the full scan follows the sync, so the app's usual syncs pay the debt. When that scan
    /// fails this throws and the scan stays owed; what the sync found is kept.
    func sync() async throws {
        let open = try requireOpen()
        _ = try await open.wallet.sync()
        guard let stopGap = try await owedScanStopGap(open) else { return }
        if let running = owedScan, running.wallet === open.wallet {
            return try await running.task.value
        }
        let task = Task { try await scan(open, stopGap: stopGap) }
        owedScan = (open.wallet, task)
        defer {
            if owedScan?.task == task {
                owedScan = nil
            }
        }
        try await task.value
    }

    /// Scans every account again until `stopGap` unused addresses in a row: 20 when `nil`, 1 to 1000, and never less
    /// than the gap the wallet requires.
    func fullScan(stopGap: UInt32? = nil) async throws {
        let open = try requireOpen()
        let requested = OnchainWalletFloors.clamped(stopGap ?? Self.defaultStopGap)
        try await scan(open, stopGap: max(requested, floors(open).requiredGap ?? 0))
    }

    private func owedScanStopGap(_ open: OpenedWallet) async throws -> UInt32? {
        let floors = try floors(open)
        guard let requiredGap = floors.requiredGap else { return nil }
        return try await Self.loadedAccounts(open.wallet).contains(where: floors.isScanOwed) ? requiredGap : nil
    }

    private func scan(_ open: OpenedWallet, stopGap: UInt32) async throws {
        let wallet = open.wallet
        // Fixed before the scan starts: a scan says how far past the revealed addresses nothing was paid, so it counts
        // for an account that was revealed to its floor then, and that the caller did not reveal further meanwhile
        let ready: [OnchainAccount: Int] = try await storeTurn.withTurn {
            let floors = try floors(open)
            var ready: [OnchainAccount: Int] = [:]
            for account in try await Self.loadedAccounts(wallet) {
                do {
                    try await Self.revealToFloor(wallet, floors, account)
                    ready[account] = opened?.reveals[account] ?? 0
                } catch {
                    Logger.error("Failed to reveal \(account.floorKey) before a scan: \(Self.redacted(error))", context: Self.context)
                }
            }
            return ready
        }
        let result = try await wallet.fullScan(stopGap: stopGap)
        try await storeTurn.withTurn {
            // Only for the wallet that was scanned: a store replaced or wiped meanwhile needs a scan of its own
            guard let current = opened, current.wallet === wallet else { return }
            // bitkit-core leaves out an account that was loaded after the scan began
            let covered = result.syncedAccounts
                .filter { $0.kind == .fullScan }
                .map { OnchainAccount(core: $0.account) }
                .filter { ready[$0] == (current.reveals[$0] ?? 0) }
            try updateFloors(open) { $0.scanned(stopGap: stopGap, accounts: covered) }
            Logger.info("Ran full scan with stop gap \(stopGap) of \(covered.count) accounts", context: Self.context)
        }
    }

    /// Moves the open wallet to another Electrum server and syncs with it. When that sync fails, or the caller was
    /// cancelled meanwhile, the wallet goes back to the server it had and this throws. The caller saves the setting
    /// after this returns, so that the next `open` names the server the wallet closed with.
    ///
    /// The wallet is not reopened with the new server: only this call makes it forget what the old server missed.
    func setElectrumServer(_ url: String) async throws {
        try await serverChange.withTurn {
            let wallet = try wallet()
            let previousUrl = try await wallet.status().electrumUrl
            try await wallet.setElectrumServer(electrumUrl: url)
            do {
                // A cancelled caller never saves the new server, so the wallet must not stay on it. bitkit-core
                // finishes the call above also when the caller was cancelled during it.
                try Task.checkCancellation()
                _ = try await wallet.sync()
                try Task.checkCancellation()
            } catch {
                do {
                    try await wallet.setElectrumServer(electrumUrl: previousUrl)
                } catch {
                    Logger.error("Failed to restore Electrum server: \(Self.redacted(error))", context: Self.context)
                }
                throw error
            }
        }
    }

    // MARK: - Balance

    /// Over all loaded accounts. Read from the store, no network.
    func balance() async throws -> OnchainBalance {
        let balance = try await wallet().balance()
        return OnchainBalance(totalSats: balance.totalSats, spendableSats: balance.spendableSats)
    }

    func balance(account: OnchainAccount) async throws -> OnchainBalance {
        let balance = try await wallet().getBalanceForOnchainWalletAccount(
            addressType: account.addressType.core, accountIndex: account.accountIndex
        )
        return OnchainBalance(totalSats: balance.totalSats, spendableSats: balance.spendableSats)
    }

    // MARK: - Addresses

    /// Fails with `OnchainWalletScanOwed` while the account owes a scan. Returns no address at or below the account's
    /// floor, and none whose floor is not written.
    func newAddress(account: OnchainAccount?) async throws -> OnchainAddress {
        try await storeTurn.withTurn {
            let open = try requireOpen()
            // Named, so that the floor is written for the account the address came from
            let target: OnchainAccount = if let account {
                account
            } else {
                try await Self.primaryAccount(open.wallet)
            }
            let floors = try floors(open)
            if floors.isScanOwed(target) {
                throw OnchainWalletScanOwed()
            }
            // The reveal at the open or at the account's load may have failed. bitkit-core does nothing when the
            // store is there already.
            try await Self.revealToFloor(open.wallet, floors, target)
            let info = try await open.wallet.newAddressInfoForAccount(
                addressType: target.addressType.core, accountIndex: target.accountIndex
            )
            // No address leaves without its floor on disk. Neither call here ends early when the caller is cancelled,
            // so a revealed address is not left without its floor that way either.
            try updateFloors(open) { $0.raise(target, to: info.index) }
            return OnchainAddress(core: info)
        }
    }

    func addressAt(account: OnchainAccount, keychain: OnchainKeychain, index: UInt32) async throws -> OnchainAddress {
        try await OnchainAddress(core: wallet().addressInfoForAccountAtIndex(
            addressType: account.addressType.core, accountIndex: account.accountIndex, keychain: keychain.core, index: index
        ))
    }

    /// `count` addresses from `start`, derived without revealing them.
    func addresses(account: OnchainAccount, keychain: OnchainKeychain, start: UInt32, count: UInt32) async throws -> [OnchainAddress] {
        try await wallet().addressInfosForAccount(
            addressType: account.addressType.core, accountIndex: account.accountIndex, keychain: keychain.core, startIndex: start, count: count
        ).map(OnchainAddress.init(core:))
    }

    /// The addresses up to `toIndex` count as handed out. This works while a scan is owed, for the import of indexes
    /// another wallet handed out: it returns no address. On a wallet that requires a gap the account owes a scan
    /// afterwards, because the addresses it now has may have been paid. An index above `maxRevealIndex` is refused
    /// with `OnchainRevealLimitError`.
    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32) async throws {
        try await storeTurn.withTurn {
            let open = try requireOpen()
            guard toIndex <= Self.maxRevealIndex else { throw OnchainRevealLimitError() }
            // Nothing new is revealed, so no scan is owed for it. `newAddress` sees to the store being at the floor.
            if let floor = try floors(open).floorOf(account), toIndex <= floor {
                return
            }
            // Before the wallet has the addresses, so that a death in between costs a scan and not an address. A scan
            // that runs now does not count for the account either, see `scan`.
            opened?.reveals[account, default: 0] += 1
            try updateFloors(open) { $0.unscanned(account) }
            // The wallet before the floor: a floor is only ever an index the wallet accepted for this account
            try await Self.reveal(open.wallet, account, to: toIndex)
            try updateFloors(open) { $0.raise(account, to: toIndex) }
        }
    }

    // MARK: - Address types and accounts

    /// The primary address type first.
    func monitoredAddressTypes() async throws -> [AddressType] {
        try await wallet().listMonitoredAddressTypes().map(AddressType.init(core:))
    }

    func setPrimaryAddressType(_ type: AddressType) async throws {
        try await loadAccount(OnchainAccount(addressType: type)) { try await $0.setPrimaryAddressType(addressType: type.core) }
    }

    func addMonitoredAddressType(_ type: AddressType) async throws {
        try await loadAccount(OnchainAccount(addressType: type)) { try await $0.addAddressTypeToMonitor(addressType: type.core) }
    }

    func removeMonitoredAddressType(_ type: AddressType) async throws {
        try await wallet().removeAddressTypeFromMonitor(addressType: type.core)
    }

    /// The loaded accounts at index 1 and above.
    func accounts() async throws -> [OnchainAccount] {
        try await wallet().listOnchainWalletAccounts().map(OnchainAccount.init(core:))
    }

    /// Loads a watch-only account. bitkit-core refuses an `xpub` that this wallet's seed does not give.
    func addAccount(_ account: OnchainAccount, xpub: String) async throws {
        try await loadAccount(account) {
            try await $0.addOnchainWalletAccount(addressType: account.addressType.core, accountIndex: account.accountIndex, xpub: xpub)
        }
    }

    func removeAccount(_ account: OnchainAccount) async throws {
        try await wallet().removeOnchainWalletAccount(addressType: account.addressType.core, accountIndex: account.accountIndex)
    }

    // MARK: - Coins and quotes

    func spendableOutputs() async throws -> [OnchainUtxo] {
        try await wallet().listSpendableOutputs().map(OnchainUtxo.init(core:))
    }

    func selectUtxos(
        targetSats: UInt64, satsPerVByte: UInt64, algorithm: OnchainCoinSelection, from: [OnchainOutpoint]?
    ) async throws -> [OnchainUtxo] {
        try await wallet().selectUtxosWithAlgorithm(
            targetAmountSats: targetSats,
            feeRate: Self.feeRate(satsPerVByte: satsPerVByte),
            algorithm: algorithm.core,
            utxos: from?.map(\.core)
        ).map(OnchainUtxo.init(core:))
    }

    func totalFee(address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> UInt64 {
        try await wallet().calculateTotalFee(
            address: address, amountSats: amountSats, feeRate: Self.feeRate(satsPerVByte: satsPerVByte), utxosToSpend: utxos?.map(\.core)
        )
    }

    func sendAllFee(address: String, satsPerVByte: UInt64) async throws -> UInt64 {
        try await wallet().calculateSendAllFee(address: address, feeRate: Self.feeRate(satsPerVByte: satsPerVByte), utxosToSpend: nil)
    }

    /// What a send of everything, or of `utxos`, would pay and deliver now, and what it would leave in the wallet.
    func quoteSendAll(address: String, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> OnchainSendAllQuote {
        let quote = try await wallet().quoteSendAll(
            address: address, feeRate: Self.feeRate(satsPerVByte: satsPerVByte), utxosToSpend: utxos?.map(\.core)
        )
        return OnchainSendAllQuote(
            feeSats: quote.feeSats,
            recipientAmountSats: quote.recipientAmountSats,
            leftOutInputs: quote.leftOutInputs,
            leftOutSats: quote.leftOutSats
        )
    }

    func cpfpFeeRate(parentTxid: String, urgent: Bool) async throws -> UInt64 {
        try await Self.satsPerVByteCeil(wallet().calculateCpfpFeeRate(parentTxid: parentTxid, urgent: urgent, destinationAddress: nil))
    }

    // MARK: - Fee rates

    private static let satPerKwuPerSatPerVByte: UInt64 = 250

    /// bitkit-core takes sat per 1000 weight units. A rate too high for 64 bits saturates, and bitkit-core refuses it.
    static func feeRate(satsPerVByte: UInt64) -> OnchainFeeRate {
        let (rate, overflow) = satsPerVByte.multipliedReportingOverflow(by: satPerKwuPerSatPerVByte)
        return OnchainFeeRate(satPerKwu: overflow ? .max : rate)
    }

    static func satsPerVByteCeil(_ rate: OnchainFeeRate) -> UInt64 {
        rate.satPerKwu / satPerKwuPerSatPerVByte + (rate.satPerKwu % satPerKwuPerSatPerVByte == 0 ? 0 : 1)
    }

    // MARK: - Open

    private func requireOpen() throws -> OpenedWallet {
        guard let opened else { throw OnchainWalletNotOpen() }
        return opened
    }

    private func wallet() throws -> any OnchainWalletHandle {
        try requireOpen().wallet
    }

    private func openLocked(walletIndex: Int, requestedGap: UInt32?) async throws -> OnchainWalletOpenResult {
        // A failed stop is kept in `unstopped` and tried again when the store turns out to be in use
        try? await stopLocked()
        let request = try openRequest(walletIndex: walletIndex)
        let requestBefore = try markLostStore(request, requestedGap: requestedGap)
        do {
            return try await openMarked(request)
        } catch {
            // The request of an open that failed is not left for whatever wallet opens next. One that was there
            // before, from an open that died, stays.
            _ = try? floorStore.update(walletIndex: walletIndex) {
                var floors = $0
                floors?.requestedGap = requestBefore
                return floors
            }
            throw error
        }
    }

    private func openMarked(_ request: OpenRequest) async throws -> OnchainWalletOpenResult {
        let walletIndex = request.walletIndex
        let store = try await openStore(request)
        do {
            var failedAccounts = request.unsupportedAccounts
            if store.accountsLeftOut {
                failedAccounts += await addAccountsOneByOne(store.wallet, request.accounts)
            }
            for failure in failedAccounts {
                Logger.error("Failed to load watch-only account \(failure.recordId): \(Self.redacted(failure.error))", context: Self.context)
            }
            let floors = try await adoptFloors(store.wallet, walletIndex: walletIndex)
            let accounts = try await Self.loadedAccounts(store.wallet)
            var accountsBelowFloor: [OnchainAccount] = []
            for account in accounts {
                do {
                    try await Self.revealToFloor(store.wallet, floors, account)
                } catch {
                    // Balance and history do not need the reveal. `newAddress` tries it again for this account and
                    // hands out nothing until it works.
                    Logger.error("Failed to reveal \(account.floorKey) to its floor: \(Self.redacted(error))", context: Self.context)
                    accountsBelowFloor.append(account)
                }
            }
            // bitkit-core opened the store although the caller was cancelled; the wallet is stopped below
            try Task.checkCancellation()
            let owedScanStopGap = accounts.contains(where: floors.isScanOwed) ? floors.requiredGap : nil
            opened = OpenedWallet(wallet: store.wallet, walletIndex: walletIndex, walletTag: floors.walletTag, floors: floors.floors)
            Logger.info("Opened on-chain wallet \(walletIndex), owed stop gap \(owedScanStopGap.map(String.init) ?? "none")", context: Self.context)
            return OnchainWalletOpenResult(
                replacedCorruptStore: store.replacedCorruptStore,
                owedScanStopGap: owedScanStopGap,
                accountsBelowFloor: accountsBelowFloor,
                failedAccounts: failedAccounts,
                accountStoreError: request.accountStoreError
            )
        } catch {
            // A wallet that is not handed over must not keep the store
            await stopHandle(store.wallet)
            throw error
        }
    }

    private func openRequest(walletIndex: Int) throws -> OpenRequest {
        guard !environment.isRestorePending() else { throw OnchainWalletOpenError.restorePending }
        guard let mnemonic = try environment.mnemonic(walletIndex) else { throw OnchainWalletOpenError.mnemonicNotFound }
        // An empty passphrase is no passphrase
        let passphrase = try environment.passphrase(walletIndex).flatMap { $0.isEmpty ? nil : $0 }

        var accounts: [OpenRequest.Account] = []
        var unsupportedAccounts: [OnchainAccountLoadFailure] = []
        var accountStoreError: Error?
        do {
            for record in try environment.watchOnlyAccounts(walletIndex) {
                if let addressType = AddressType.from(string: record.addressType) {
                    let config = OnchainWalletAccountConfig(addressType: addressType.core, accountIndex: record.accountIndex, xpub: record.xpub)
                    accounts.append(OpenRequest.Account(recordId: record.id, config: config))
                } else {
                    unsupportedAccounts.append(OnchainAccountLoadFailure(recordId: record.id, error: OnchainWalletOpenError.unsupportedAccount))
                }
            }
        } catch {
            // The records cannot be read, so the wallet opens without them and says so
            Logger.error("Failed to read watch-only accounts: \(Self.redacted(error))", context: Self.context)
            accountStoreError = error
        }

        let storeUrl = environment.storeUrl(walletIndex)
        try environment.prepareStoreDirectory(storeUrl)
        return OpenRequest(
            walletIndex: walletIndex,
            mnemonic: mnemonic,
            passphrase: passphrase,
            config: Self.walletConfig(environment.addressTypes()),
            accounts: accounts,
            unsupportedAccounts: unsupportedAccounts,
            accountStoreError: accountStoreError,
            electrumUrl: environment.electrumUrl(),
            storePath: storeUrl.path
        )
    }

    /// The account 0 part of the config. Unconfirmed payments of others count as spendable, as in ldk-node.
    static func walletConfig(_ addressTypes: (selected: AddressType, monitored: [AddressType])) -> OnchainWalletConfig {
        var monitored: [AddressType] = []
        for type in addressTypes.monitored where type != addressTypes.selected && !monitored.contains(type) {
            monitored.append(type)
        }
        return OnchainWalletConfig(
            addressType: addressTypes.selected.core,
            addressTypesToMonitor: monitored.map(\.core),
            onchainWalletAccounts: [],
            includeUntrustedPendingInSpendable: true
        )
    }

    private func openStore(_ request: OpenRequest) async throws -> OpenedStore {
        var accounts = request.accounts.map(\.config)
        var replacedCorruptStore = false
        var stoppedLeftovers = false
        for _ in 0 ..< Self.maxOpenAttempts {
            // No wallet is open between two attempts, so ending here leaves none behind
            try Task.checkCancellation()
            do {
                var config = request.config
                config.onchainWalletAccounts = accounts
                // bitkit-core does not end this call early when the caller is cancelled, so the wallet it opens always
                // comes back here and can be stopped
                let wallet = try await core.open(request.mnemonic, request.passphrase, config, request.electrumUrl, request.storePath)
                return OpenedStore(
                    wallet: wallet,
                    replacedCorruptStore: replacedCorruptStore,
                    accountsLeftOut: accounts.count < request.accounts.count
                )
            } catch let error as OnchainWalletError {
                switch error {
                case let .StoreCorrupt(reason) where !replacedCorruptStore:
                    Logger.error("On-chain store of wallet \(request.walletIndex) is corrupt: \(Self.redacted(reason))", context: Self.context)
                    try await deleteCorruptStore(request)
                    replacedCorruptStore = true
                case .StoreInUse where !stoppedLeftovers:
                    stoppedLeftovers = true
                    await stopUnstopped()
                case .StoreInUse:
                    throw OnchainWalletOpenError.storeInUse
                case .SeedMismatch, .NetworkMismatch:
                    throw OnchainWalletOpenError.storeOfAnotherWallet
                case let .StoreUnsupportedVersion(found):
                    throw OnchainWalletOpenError.appUpdateRequired(storeVersion: found)
                case .StoreCorrupt, .InvalidMnemonic, .InvalidServerUrl:
                    // None of these is about a watch-only account, and a second corrupt store is not deleted
                    throw error
                default:
                    guard !accounts.isEmpty else { throw error }
                    // The error does not say which account it is about, so the wallet opens without the watch-only
                    // ones and they are loaded one by one after it, which names the ones that fail
                    Logger.error("Failed to open on-chain wallet with watch-only accounts: \(Self.redacted(error))", context: Self.context)
                    accounts = []
                }
            }
        }
        // Every failure above either ends the open or can happen once
        throw OnchainWalletOpenError.storeInUse
    }

    /// Written before the store is opened: afterwards a new store looks like the one that was lost. bitkit-core opens
    /// a missing or empty store file as a new store, without an error.
    ///
    /// The gap the caller asks for is written here too, apart from the rest, so that it is still owed when the app
    /// dies before the open ends. Returns the request that was there before.
    private func markLostStore(_ request: OpenRequest, requestedGap: UInt32?) throws -> UInt32? {
        let storeExists = core.storeExists(request.storePath)
        let walletIndex = request.walletIndex
        var requestBefore: UInt32?
        try floorStore.update(walletIndex: walletIndex) { floors in
            requestBefore = floors?.requestedGap
            var marked: OnchainWalletFloors
            if let floors, storeExists || !floors.isOfAStore {
                marked = floors
            } else if let floors {
                // The record is of a wallet that had a store, and the store is gone or empty. What took it may have
                // put back an old floor file too, as a device backup does.
                Logger.error("Lost on-chain store of wallet \(walletIndex)", context: Self.context)
                marked = floors.withLostStore()
            } else if storeExists {
                // A store without its record: what was handed out and what was scanned is not known
                Logger.error("Found on-chain store of wallet \(walletIndex) without its floors", context: Self.context)
                marked = .lost
            } else {
                // The first open. The empty record says that the store which follows is new.
                marked = OnchainWalletFloors()
            }
            marked.requestedGap = [requestBefore, requestedGap].compactMap { $0 }.max()
            return marked
        }
        return requestBefore
    }

    /// The only place that deletes a store because of an error. That the store is lost is written before it goes, so
    /// it is known however far the rest gets. A failure to write it leaves the store where it is.
    private func deleteCorruptStore(_ request: OpenRequest) async throws {
        try floorStore.update(walletIndex: request.walletIndex) { ($0 ?? OnchainWalletFloors()).withLostStore() }
        Logger.error("Deleting corrupt on-chain store of wallet \(request.walletIndex)", context: Self.context)
        try await core.deleteStore(request.storePath)
    }

    private func addAccountsOneByOne(_ wallet: any OnchainWalletHandle, _ accounts: [OpenRequest.Account]) async -> [OnchainAccountLoadFailure] {
        var failures: [OnchainAccountLoadFailure] = []
        for account in accounts {
            do {
                try await wallet.addOnchainWalletAccount(
                    addressType: account.config.addressType, accountIndex: account.config.accountIndex, xpub: account.config.xpub
                )
            } catch {
                failures.append(OnchainAccountLoadFailure(recordId: account.recordId, error: error))
            }
        }
        return failures
    }

    // MARK: - Floors

    /// The record gets the tag of the wallet that opened. A record with another tag is of another seed or network: a
    /// wipe removed that wallet's store and not its record. Its floors, its scans and its gap say nothing about this
    /// wallet. The requested gap is taken over whatever the tag: it was asked for at this open, or at one that died,
    /// and a scan too many is safe. A record with floors and no tag is not one this service wrote, and whose
    /// floors they are is not known: they are dropped, and the wallet owes the recovery scan as after a lost store.
    private func adoptFloors(_ wallet: any OnchainWalletHandle, walletIndex: Int) async throws -> OnchainWalletFloors {
        let tag = try await Self.walletTag(wallet)
        let adopted = try floorStore.update(walletIndex: walletIndex) { floors in
            var own = floors.flatMap { $0.walletTag == nil || $0.walletTag == tag ? $0 : nil }
            if let untagged = own, untagged.walletTag == nil, !untagged.floors.isEmpty {
                // They may as well be this wallet's, so what it handed out is no longer known
                own = untagged.withLostStore()
                own?.floors = [:]
            }
            if floors != nil, own?.floors != floors?.floors {
                Logger.warn("Dropped floors of another wallet at index \(walletIndex)", context: Self.context)
            }
            var kept = (own ?? OnchainWalletFloors()).withoutFloorsAbove(Self.maxIndex)
            kept.walletTag = tag
            kept.requestedGap = nil
            return floors?.requestedGap.map(kept.requireGap) ?? kept
        }
        return adopted ?? .lost
    }

    /// The record of the open wallet. One that is gone while the wallet is open was lost, and is not started again
    /// as if nothing had been handed out or owed.
    private func floors(_ open: OpenedWallet) throws -> OnchainWalletFloors {
        try updateFloors(open) { $0 }
    }

    @discardableResult
    private func updateFloors(_ open: OpenedWallet, _ transform: (OnchainWalletFloors) -> OnchainWalletFloors) throws -> OnchainWalletFloors {
        // Not for a wallet that was stopped or wiped meanwhile: this would bring back the record a wipe removed
        guard opened?.wallet === open.wallet else { throw OnchainWalletNotOpen() }
        let updated = try floorStore.update(walletIndex: open.walletIndex) {
            // A record that was lost while the wallet is open gets back the floors and the tag this session knows.
            // Without the tag another seed would take the floors for its own.
            var floors = $0 ?? .lost
            floors.floors.merge(opened?.floors ?? [:]) { max($0, $1) }
            floors.walletTag = open.walletTag
            return transform(floors)
        } ?? .lost
        opened?.floors = updated.floors
        return updated
    }

    /// Loads an account and reveals it up to its floor in one turn, so that no address comes from it in between.
    /// bitkit-core keeps the stored data of an account that was unloaded, so one that was scanned stays scanned.
    private func loadAccount(_ account: OnchainAccount, _ load: (any OnchainWalletHandle) async throws -> Void) async throws {
        try await storeTurn.withTurn {
            let open = try requireOpen()
            try await load(open.wallet)
            // When this fails the account stays loaded, and `newAddress` reveals again before it hands anything out
            try await Self.revealToFloor(open.wallet, floors(open), account)
        }
    }

    /// Reveals at every open, load, scan and new address, with no record of what was revealed before: bitkit-core
    /// ignores an index at or below the one its store has, and a record could say "revealed" about a store that was
    /// replaced since.
    private static func revealToFloor(_ wallet: any OnchainWalletHandle, _ floors: OnchainWalletFloors, _ account: OnchainAccount) async throws {
        guard let floor = floors.floorOf(account) else { return }
        try await reveal(wallet, account, to: floor)
    }

    /// One call of bitkit-core goes a limited way ahead (10,000) and names how far. This goes there and asks again,
    /// while that gets further, and stops between two steps when the caller was cancelled.
    private static func reveal(_ wallet: any OnchainWalletHandle, _ account: OnchainAccount, to index: UInt32) async throws {
        var reachedIndex: UInt32?
        while true {
            do {
                return try await wallet.revealReceiveAddressesToAccount(
                    addressType: account.addressType.core, accountIndex: account.accountIndex, index: index
                )
            } catch let OnchainWalletError.RevealLimitExceeded(maxIndex) {
                if let reachedIndex, maxIndex <= reachedIndex {
                    throw OnchainRevealLimitError()
                }
                try Task.checkCancellation()
                try await wallet.revealReceiveAddressesToAccount(
                    addressType: account.addressType.core, accountIndex: account.accountIndex, index: maxIndex
                )
                reachedIndex = maxIndex
            }
        }
    }

    /// Tells the wallets of two seeds or networks apart without storing anything of either: a hash of an account
    /// public key. The key itself is never logged or stored by the app.
    private static func walletTag(_ wallet: any OnchainWalletHandle) async throws -> String {
        let xpub = try await wallet.exportOnchainWalletAccountXpub(addressType: .nativeSegwit, accountIndex: 0)
        return SHA256.hash(data: Data(xpub.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func primaryAccount(_ wallet: any OnchainWalletHandle) async throws -> OnchainAccount {
        guard let primary = try await wallet.listMonitoredAddressTypes().first else { throw OnchainWalletNotOpen() }
        return OnchainAccount(addressType: AddressType(core: primary))
    }

    private static func loadedAccounts(_ wallet: any OnchainWalletHandle) async throws -> [OnchainAccount] {
        let mainAccounts = try await wallet.listMonitoredAddressTypes().map { OnchainAccount(addressType: AddressType(core: $0)) }
        return try await mainAccounts + wallet.listOnchainWalletAccounts().map(OnchainAccount.init(core:))
    }

    // MARK: - Logs

    /// An error as it goes to the log. bitkit-core's errors carry no key today, but their text comes from the
    /// libraries below it, so anything shaped like an extended key is cut out.
    static func redacted(_ error: Error) -> String {
        redacted(String(describing: error))
    }

    static func redacted(_ text: String) -> String {
        text.replacingOccurrences(of: "[A-Za-z]p(ub|rv)[1-9A-HJ-NP-Za-km-z]{20,}", with: "<key>", options: .regularExpression)
    }

    // MARK: - Stop

    private func stopLocked() async throws {
        guard let current = opened else { return }
        opened = nil
        if let error = await stopHandle(current.wallet) {
            throw error
        }
    }

    @discardableResult
    private func stopHandle(_ wallet: any OnchainWalletHandle) async -> Error? {
        do {
            try await wallet.stop()
            return nil
        } catch {
            unstopped.append(wallet)
            Logger.error("Failed to stop on-chain wallet: \(Self.redacted(error))", context: Self.context)
            return error
        }
    }

    private func stopUnstopped() async {
        let wallets = unstopped
        unstopped = []
        for wallet in wallets {
            await stopHandle(wallet)
        }
    }
}

// MARK: - Results and errors

/// What `OnchainWalletService.open` did besides opening.
struct OnchainWalletOpenResult {
    /// The store could not be read and was replaced by a new one.
    var replacedCorruptStore = false
    /// Not `nil` while a loaded account hands out no address, see `OnchainWalletScanOwed`.
    var owedScanStopGap: UInt32?
    /// The accounts that could not be revealed to their floor. Each hands out no address until that works.
    var accountsBelowFloor: [OnchainAccount] = []
    /// The watch-only accounts that did not load. The wallet is open without them.
    var failedAccounts: [OnchainAccountLoadFailure] = []
    /// Why the watch-only accounts could not be read. The wallet is open without any of them.
    var accountStoreError: Error?
}

/// A watch-only account the wallet was opened without, by the id of its record.
struct OnchainAccountLoadFailure {
    let recordId: UUID
    let error: Error
}

enum OnchainWalletOpenError: Error, Equatable {
    /// A wallet restore has not finished, so the settings the wallet opens with are not final.
    case restorePending
    case mnemonicNotFound
    /// The store was written with another seed or for another network. It is left as it is.
    case storeOfAnotherWallet
    /// The store was written by a newer version of the app. It is left as it is.
    case appUpdateRequired(storeVersion: UInt32)
    /// The store stayed in use after the wallets this service knows of were stopped.
    case storeInUse
    /// The record names an address type the wallet does not have.
    case unsupportedAccount
}

struct OnchainWalletNotOpen: Error {}

/// The seed was used before this store existed, or a store of it was lost, and no full scan has covered the account
/// since. Its next address could be one that was handed out, or paid, before. `OnchainWalletService.sync` runs the
/// scan.
struct OnchainWalletScanOwed: Error, Equatable {}

/// The index is further than `revealReceiveAddresses` takes, or the wallet did not get closer to it.
struct OnchainRevealLimitError: Error, Equatable {}

struct OnchainSendAllQuote: Equatable, Sendable {
    let feeSats: UInt64
    /// What arrives at the address.
    let recipientAmountSats: UInt64
    /// Coins that stay in the wallet because each costs more in fee than it holds, and their value.
    let leftOutInputs: UInt32
    let leftOutSats: UInt64
}

private struct OpenedWallet {
    let wallet: any OnchainWalletHandle
    let walletIndex: Int
    /// The tag the record got at the open.
    let walletTag: String?
    /// The floors as this session last read or wrote them.
    var floors: [String: UInt32]
    /// How often the caller revealed addresses of an account. Changed during the service's store turn.
    var reveals: [OnchainAccount: Int] = [:]
}

private struct OpenedStore {
    let wallet: any OnchainWalletHandle
    let replacedCorruptStore: Bool
    let accountsLeftOut: Bool
}

/// It holds the mnemonic, the passphrase and the xpubs, so it shows none of its fields to `print`, string
/// interpolation or `dump`.
private struct OpenRequest: CustomReflectable {
    struct Account {
        let recordId: UUID
        let config: OnchainWalletAccountConfig
    }

    let walletIndex: Int
    let mnemonic: String
    let passphrase: String?
    let config: OnchainWalletConfig
    let accounts: [Account]
    let unsupportedAccounts: [OnchainAccountLoadFailure]
    let accountStoreError: Error?
    let electrumUrl: String
    let storePath: String

    var customMirror: Mirror {
        Mirror(self, children: [])
    }
}

// MARK: - Seams

/// The calls of bitkit-core's `OnchainWallet` this service uses, so that a test can stand in for the wallet.
protocol OnchainWalletHandle: AnyObject, Sendable {
    func sync() async throws -> OnchainSyncResult
    func fullScan(stopGap: UInt32?) async throws -> OnchainSyncResult
    func setElectrumServer(electrumUrl: String) async throws
    func status() async throws -> OnchainWalletStatus
    func stop() async throws

    func balance() async throws -> OnchainWalletBalance
    func getBalanceForOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws -> OnchainAddressTypeBalance

    func newAddressInfoForAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws -> OnchainAddressInfo
    func addressInfoForAccountAtIndex(
        addressType: OnchainAddressType, accountIndex: UInt32, keychain: OnchainKeychainKind, index: UInt32
    ) async throws -> OnchainAddressInfo
    func addressInfosForAccount(
        addressType: OnchainAddressType, accountIndex: UInt32, keychain: OnchainKeychainKind, startIndex: UInt32, count: UInt32
    ) async throws -> [OnchainAddressInfo]
    func revealReceiveAddressesToAccount(addressType: OnchainAddressType, accountIndex: UInt32, index: UInt32) async throws

    func listMonitoredAddressTypes() async throws -> [OnchainAddressType]
    func addAddressTypeToMonitor(addressType: OnchainAddressType) async throws
    func removeAddressTypeFromMonitor(addressType: OnchainAddressType) async throws
    func setPrimaryAddressType(addressType: OnchainAddressType) async throws
    func exportOnchainWalletAccountXpub(addressType: OnchainAddressType, accountIndex: UInt32) async throws -> String
    func addOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32, xpub: String) async throws
    func removeOnchainWalletAccount(addressType: OnchainAddressType, accountIndex: UInt32) async throws
    func listOnchainWalletAccounts() async throws -> [OnchainWalletAccount]

    func listSpendableOutputs() async throws -> [OnchainWalletUtxo]
    func selectUtxosWithAlgorithm(
        targetAmountSats: UInt64, feeRate: OnchainFeeRate, algorithm: OnchainCoinSelectionAlgorithm, utxos: [OnchainOutPoint]?
    ) async throws -> [OnchainWalletUtxo]
    func calculateTotalFee(address: String, amountSats: UInt64, feeRate: OnchainFeeRate, utxosToSpend: [OnchainOutPoint]?) async throws -> UInt64
    func calculateSendAllFee(address: String, feeRate: OnchainFeeRate, utxosToSpend: [OnchainOutPoint]?) async throws -> UInt64
    func quoteSendAll(address: String, feeRate: OnchainFeeRate, utxosToSpend: [OnchainOutPoint]?) async throws -> BitkitCore.OnchainSendAllQuote
    func calculateCpfpFeeRate(parentTxid: String, urgent: Bool, destinationAddress: String?) async throws -> OnchainFeeRate
}

extension OnchainWallet: OnchainWalletHandle {}

/// The calls of bitkit-core that take no wallet object.
struct OnchainWalletCore: Sendable {
    var open: @Sendable (
        _ mnemonic: String, _ passphrase: String?, _ config: OnchainWalletConfig, _ electrumUrl: String, _ storagePath: String
    ) async throws -> any OnchainWalletHandle
    var deleteStore: @Sendable (_ storagePath: String) async throws -> Void
    /// Whether the store directory holds a store file that is not empty.
    var storeExists: @Sendable (_ storagePath: String) -> Bool

    /// The file bitkit-core keeps a store in.
    static let storeFileName = "onchain_wallet.sqlite"

    static func live(network: BitkitCore.Network = Env.bitkitCoreNetwork) -> OnchainWalletCore {
        OnchainWalletCore(
            open: { mnemonic, passphrase, config, electrumUrl, storagePath in
                try await OnchainWallet.open(
                    mnemonic: mnemonic,
                    passphrase: passphrase,
                    network: network,
                    config: config,
                    electrumUrl: electrumUrl,
                    storagePath: storagePath
                )
            },
            deleteStore: { try await onchainWalletDeleteStore(storagePath: $0) },
            storeExists: {
                let file = URL(fileURLWithPath: $0).appendingPathComponent(storeFileName).path
                let size = (try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? UInt64
                return (size ?? 0) > 0
            }
        )
    }
}

/// What the wallet opens with: the seed, the settings and where its store is.
struct OnchainWalletEnvironment: Sendable {
    var isRestorePending: @Sendable () -> Bool
    var mnemonic: @Sendable (_ walletIndex: Int) throws -> String?
    var passphrase: @Sendable (_ walletIndex: Int) throws -> String?
    var addressTypes: @Sendable () -> (selected: AddressType, monitored: [AddressType])
    /// The records to load: tracked, and set up or being set up.
    var watchOnlyAccounts: @Sendable (_ walletIndex: Int) throws -> [WatchOnlyAccountRecord]
    var electrumUrl: @Sendable () -> String
    var storeUrl: @Sendable (_ walletIndex: Int) -> URL
    var prepareStoreDirectory: @Sendable (URL) throws -> Void

    static let live = OnchainWalletEnvironment(
        isRestorePending: { BackupService.shared.hasPendingWalletRestore() },
        mnemonic: { try Keychain.loadString(key: .bip39Mnemonic(index: $0)) },
        passphrase: { try Keychain.loadString(key: .bip39Passphrase(index: $0)) },
        addressTypes: {
            let state = LightningService.addressTypeStateFromUserDefaults()
            return (state.selectedType, state.monitoredTypes)
        },
        watchOnlyAccounts: { try WatchOnlyAccountStore.enabledAccounts(for: $0) },
        electrumUrl: { ElectrumConfigService().getCurrentServer().fullUrl },
        storeUrl: { OnchainWalletStorage.storeUrl(walletIndex: $0) },
        prepareStoreDirectory: { try OnchainWalletStorage.prepareDirectory($0, isBackedUp: false) }
    )
}

/// Where the wallet keeps its files: the app's own Application Support directory, not the app group.
///
/// - The notification extension cannot reach this directory, so it cannot open the store.
/// - iOS ends a suspended app that holds a file lock only for files in a shared container. A write to the store that
///   a suspension cuts in two therefore waits for the app to run again, or is rolled back by SQLite when the app is
///   ended for another reason, and needs no background task.
enum OnchainWalletStorage {
    static var rootUrl: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Tests run inside the app, so they get a directory of their own
        return Env.isUnitTest ? applicationSupport.appendingPathComponent("unit-tests") : applicationSupport
    }

    /// The directory of the bitkit-core wallet store. Only one open wallet may use it at a time.
    static func storeUrl(walletIndex: Int) -> URL {
        walletUrl(walletIndex).appendingPathComponent("onchain")
    }

    static func revealFloorsUrl(walletIndex: Int) -> URL {
        walletUrl(walletIndex).appendingPathComponent("onchain-floors").appendingPathComponent("reveal-floors.json")
    }

    private static func walletUrl(_ walletIndex: Int) -> URL {
        rootUrl.appendingPathComponent(Env.networkName).appendingPathComponent("wallet\(walletIndex)")
    }

    /// Creates the directory, if needed, with the settings its files take over.
    ///
    /// - Protection until the first unlock, like the keychain item of the seed: the wallet writes while the phone is
    ///   locked, when a sync that started before the lock ends, and stricter protection would fail those writes.
    /// - `isBackedUp` false keeps the directory out of iCloud and device backups. A store from a backup is older than
    ///   the wallet: it has revealed fewer addresses than were handed out, and it lacks the transactions sent since,
    ///   which the wallet needs to keep a payment from being made twice. A new store that is scanned is right; an old
    ///   one looks right and is not. The seed is not in a backup either, so a restored store would come without it.
    static func prepareDirectory(_ url: URL, isBackedUp: Bool) throws {
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: protection)
        try FileManager.default.setAttributes(protection, ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = !isBackedUp
        var url = url
        try url.setResourceValues(values)
    }
}

/// Lets one caller at a time through a section that suspends. A wait cannot be cancelled: the callers here stop and
/// clean up wallets, which a cancelled task has to do as well.
final class OnchainTurnGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isTaken = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withTurn<T>(_ work: () async throws -> T) async rethrows -> T {
        await take()
        defer { giveBack() }
        return try await work()
    }

    private func take() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isTaken {
                waiters.append(continuation)
                lock.unlock()
            } else {
                isTaken = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    private func giveBack() {
        lock.lock()
        if waiters.isEmpty {
            isTaken = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

// MARK: - bitkit-core types

extension AddressType {
    init(core type: OnchainAddressType) {
        switch type {
        case .legacy: self = .legacy
        case .nestedSegwit: self = .nestedSegwit
        case .nativeSegwit: self = .nativeSegwit
        case .taproot: self = .taproot
        }
    }

    var core: OnchainAddressType {
        switch self {
        case .legacy: .legacy
        case .nestedSegwit: .nestedSegwit
        case .nativeSegwit: .nativeSegwit
        case .taproot: .taproot
        }
    }
}

extension OnchainKeychain {
    init(core keychain: OnchainKeychainKind) {
        switch keychain {
        case .external: self = .receive
        case .internal: self = .change
        }
    }

    var core: OnchainKeychainKind {
        switch self {
        case .receive: .external
        case .change: .internal
        }
    }
}

extension OnchainCoinSelection {
    var core: OnchainCoinSelectionAlgorithm {
        switch self {
        case .branchAndBound: .branchAndBound
        case .largestFirst: .largestFirst
        case .oldestFirst: .oldestFirst
        case .singleRandomDraw: .singleRandomDraw
        }
    }
}

extension OnchainAccount {
    init(core account: OnchainWalletAccount) {
        self.init(addressType: AddressType(core: account.addressType), accountIndex: account.accountIndex)
    }
}

extension OnchainAddress {
    init(core info: OnchainAddressInfo) {
        self.init(address: info.address, index: info.index, keychain: OnchainKeychain(core: info.keychain))
    }
}

extension OnchainOutpoint {
    var core: OnchainOutPoint {
        OnchainOutPoint(txid: txid, vout: vout)
    }
}

extension OnchainUtxo {
    init(core utxo: OnchainWalletUtxo) {
        self.init(outpoint: OnchainOutpoint(txid: utxo.txid, vout: utxo.vout), valueSats: utxo.valueSats)
    }
}
