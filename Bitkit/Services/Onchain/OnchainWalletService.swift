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
actor OnchainWalletService: OnchainBackend {
    static let shared = OnchainWalletService()

    private static let context = "OnchainWalletService"

    /// One open, and one more after each of: a deleted corrupt store, a store in use, accounts left out.
    private static let maxOpenAttempts = 4

    /// One reveal call goes 10,000 addresses ahead at most, so this reaches ten million.
    private static let maxRevealSteps = 1000

    /// The widest scan bitkit-core runs, for a store that went missing or is rebuilt from floors that were lost once.
    static let wideStopGap: UInt32 = 1000

    private let core: OnchainWalletCore
    private let environment: OnchainWalletEnvironment
    private let floorStore: OnchainRevealFloorStore

    /// Opening, stopping and wiping take turns. A store may have one open wallet only, and an open that ran beside a
    /// stop or another open could leave two, or delete a store that a wallet still writes to.
    private let lifecycle = OnchainTurnGate()

    /// Handing out an address and writing its floor take turns with whatever reads the floors to reveal a store up to
    /// them: the recovery of a corrupt store, an open, and the load of an account. So every address handed out before
    /// has its floor on disk when the floors are read, and no address comes from an account that is not yet revealed
    /// up to its floor. Taken after `lifecycle`, never before.
    private let floorGate = OnchainTurnGate()

    /// A server change is "set, sync, set back on failure". Two at once could each set the other's server back and
    /// leave the wallet on a server the settings do not name.
    private let serverChange = OnchainTurnGate()

    private var opened: OpenedWallet?

    /// The scan that is owed, while it runs.
    private var owedScan: (wallet: any OnchainWalletHandle, task: Task<Void, Error>)?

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
    /// A corrupt store is replaced: see `OnchainWalletOpenResult`. No other failure deletes a store. Watch-only accounts
    /// that do not load are left out and reported, so that they cannot keep the wallet closed.
    ///
    /// A store that replaces a lost one hands out no new address until a full scan of it has ended: see
    /// `OnchainWalletFullScanPending`.
    func open(walletIndex: Int) async throws -> OnchainWalletOpenResult {
        let (wallet, openResult) = try await lifecycle.withTurn { try await openLocked(walletIndex: walletIndex) }
        var result = openResult
        // A scan left over from an earlier open is not waited for here, so that an open stays quick without a
        // network: the next `sync` runs it.
        guard result.recoveredCorruptStore || result.storeWasMissing, let scan = result.pendingFullScan else { return result }

        // Outside the turn, so that a stop does not wait for the scan: it ends the scan instead.
        do {
            try await runOwedScan(wallet, stopGap: scan.stopGap)
            result.pendingFullScan = nil
        } catch {
            Logger.warn("Failed full scan of replaced on-chain store: \(Self.redacted(error))", context: Self.context)
            result.fullScanError = error
        }
        return result
    }

    /// Stops the open wallet, if any. After it every wallet call fails until `open`.
    func stop() async throws {
        try await lifecycle.withTurn { try await stopLocked() }
    }

    /// Stops the wallet of `walletIndex` if it is open, then deletes its store and its floors.
    func wipe(walletIndex: Int) async throws {
        try await lifecycle.withTurn {
            if opened?.walletIndex == walletIndex {
                try await stopLocked()
            }
            await stopUnstopped()
            try await floorGate.withTurn {
                try await core.deleteStore(environment.storeUrl(walletIndex).path)
                try floorStore.clear(walletIndex: walletIndex)
            }
        }
        Logger.info("Wiped on-chain wallet \(walletIndex)", context: Self.context)
    }

    // MARK: - Sync

    /// Brings the store up to date with the Electrum server. A call made while a sync runs joins it.
    ///
    /// While a full scan is owed, this runs that scan instead, until one has succeeded. Calls made meanwhile wait for
    /// the same scan.
    func sync() async throws {
        let open = try requireOpen()
        if let scan = open.pendingFullScan {
            try await runOwedScan(open.wallet, stopGap: scan.stopGap)
        } else {
            _ = try await open.wallet.sync()
        }
    }

    /// Scans every account again until `stopGap` unused addresses in a row, 20 when `nil`.
    func fullScan(stopGap: UInt32? = nil) async throws {
        try await runFullScan(wallet(), stopGap: stopGap)
    }

    /// Says that the seed of `walletIndex` was used before this store saw it: it was restored, or ldk-node ran it.
    /// Called before the first `open`, and after a `wipe` if there was one. The wallet then hands out no new address
    /// until a full scan with at least `stopGap` has succeeded, as after a lost store. Floors can still be raised and
    /// revealed meanwhile, which the import of ldk-node's indexes needs.
    func oweFullScan(walletIndex: Int, stopGap: UInt32? = nil) async throws {
        try await floorGate.withTurn {
            let floors = try floorStore.setFullScanPending(walletIndex: walletIndex, true, stopGap: stopGap)
            if opened?.walletIndex == walletIndex {
                opened?.pendingFullScan = Self.pendingFullScan(floors)
            }
        }
    }

    /// bitkit-core does not join full scans, so the callers that find a scan owed share one here.
    private func runOwedScan(_ wallet: any OnchainWalletHandle, stopGap: UInt32?) async throws {
        if let running = owedScan, running.wallet === wallet {
            return try await running.task.value
        }
        let task = Task { try await self.runFullScan(wallet, stopGap: stopGap) }
        owedScan = (wallet, task)
        defer {
            if owedScan?.task == task {
                owedScan = nil
            }
        }
        try await task.value
    }

    private static func pendingFullScan(_ floors: OnchainRevealFloors) -> OnchainPendingFullScan? {
        guard floors.isFullScanPending else { return nil }
        let incompleteGap = floors.isComplete ? nil : wideStopGap
        return OnchainPendingFullScan(stopGap: OnchainPendingFullScan.wider(floors.fullScanStopGap, incompleteGap))
    }

    private func runFullScan(_ wallet: any OnchainWalletHandle, stopGap: UInt32?) async throws {
        _ = try await wallet.fullScan(stopGap: stopGap)
        // A wallet opened meanwhile may have replaced its store again, and that scan is its own
        guard let open = opened, open.wallet === wallet, let pending = open.pendingFullScan,
              OnchainPendingFullScan(stopGap: stopGap).covers(pending)
        else { return }
        try floorStore.setFullScanPending(walletIndex: open.walletIndex, false)
        opened?.pendingFullScan = nil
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

    func newAddress(account: OnchainAccount?) async throws -> OnchainAddress {
        try await floorGate.withTurn {
            let open = try requireOpenForNewAddresses()
            // Named, so that the floor is written for the account the address came from even when the primary type
            // changes meanwhile
            let target: OnchainAccount = if let account {
                account
            } else {
                try await Self.primaryAccount(open.wallet)
            }
            let info = try await open.wallet.newAddressInfoForAccount(
                addressType: target.addressType.core, accountIndex: target.accountIndex
            )
            // No address leaves without its floor on disk. Neither call here ends early when the caller is cancelled,
            // so a revealed address is not left without its floor that way either.
            try floorStore.raise(walletIndex: open.walletIndex, account: target, to: info.index)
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

    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32) async throws {
        try await floorGate.withTurn {
            // Not refused while a scan is owed: this hands out nothing, and the import of earlier indexes runs then
            let open = try requireOpen()
            // The store first: a floor is only ever an index the wallet accepted for this account. One it refuses
            // would make every later open fail, since an open reveals up to the floors.
            try await Self.reveal(open.wallet, account, to: toIndex)
            try floorStore.raise(walletIndex: open.walletIndex, account: account, to: toIndex)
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

    /// A sync reveals addresses up to any payment it finds, so a store that was lost may have been ahead of the
    /// floors. Until the store that replaced it has been scanned, its next address may be one that was paid before.
    private func requireOpenForNewAddresses() throws -> OpenedWallet {
        let open = try requireOpen()
        if let scan = open.pendingFullScan {
            throw OnchainWalletFullScanPending(stopGap: scan.stopGap)
        }
        return open
    }

    private func openLocked(walletIndex: Int) async throws -> (any OnchainWalletHandle, OnchainWalletOpenResult) {
        // A failed stop is kept in `unstopped` and tried again when the store turns out to be in use
        try? await stopLocked()
        let request = try openRequest(walletIndex: walletIndex)
        let storeWasMissing = try await markLostStore(request)
        let store = try await openStore(request)
        do {
            var failedAccounts = request.unsupportedAccounts
            if store.accountsLeftOut {
                failedAccounts += await addAccountsOneByOne(store.wallet, request.accounts)
            }
            for failure in failedAccounts {
                Logger.error("Failed to load watch-only account \(failure.recordId): \(Self.redacted(failure.error))", context: Self.context)
            }
            let floors = try await revealToFloors(store.wallet, walletIndex: walletIndex)
            // bitkit-core opened the store although the caller was cancelled; the wallet is stopped below
            try Task.checkCancellation()
            let pendingFullScan = Self.pendingFullScan(floors)
            opened = OpenedWallet(wallet: store.wallet, walletIndex: walletIndex, pendingFullScan: pendingFullScan)
            Logger.info("Opened on-chain wallet \(walletIndex)", context: Self.context)
            let result = OnchainWalletOpenResult(
                recoveredCorruptStore: store.recoveredCorruptStore,
                storeWasMissing: storeWasMissing,
                pendingFullScan: pendingFullScan,
                floorsIncomplete: !floors.isComplete,
                failedAccounts: failedAccounts,
                accountRecordsError: request.accountRecordsError
            )
            return (store.wallet, result)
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
        var accountRecordsError: Error?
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
            accountRecordsError = error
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
            accountRecordsError: accountRecordsError,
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
        var recoveredCorruptStore = false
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
                    recoveredCorruptStore: recoveredCorruptStore,
                    accountsLeftOut: accounts.count < request.accounts.count
                )
            } catch let error as OnchainWalletError {
                switch error {
                case let .StoreCorrupt(reason) where !recoveredCorruptStore:
                    Logger.error("On-chain store of wallet \(request.walletIndex) is corrupt: \(Self.redacted(reason))", context: Self.context)
                    try await deleteCorruptStore(request)
                    recoveredCorruptStore = true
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

    /// bitkit-core opens a missing or empty store file as a new store, without an error. When the floor file shows
    /// that a store was there before, that is a lost store, and the new one owes a full scan. The mark is on disk
    /// before bitkit-core creates the file.
    ///
    /// The tag alone is such a trace: it is written at the first open, and a sync reveals addresses in the store
    /// before the app hands one out. The scan is the wide one, because the floor file may be as old as the store was
    /// new: a device backup holds the floors and not the store.
    private func markLostStore(_ request: OpenRequest) async throws -> Bool {
        guard !core.storeExists(request.storePath) else { return false }
        return try await floorGate.withTurn {
            let floors = try floorStore.load(walletIndex: request.walletIndex)
            guard floors.walletTag != nil || !floors.floors.isEmpty || !floors.isComplete else { return false }
            Logger.error("On-chain store of wallet \(request.walletIndex) is missing", context: Self.context)
            try floorStore.setFullScanPending(walletIndex: request.walletIndex, true, stopGap: Self.wideStopGap)
            return true
        }
    }

    /// The only place that deletes a store because of an error.
    private func deleteCorruptStore(_ request: OpenRequest) async throws {
        try await floorGate.withTurn {
            // The floors have to be readable, and the scan the new store needs has to be on disk, before the store
            // goes. A failure here leaves the store where it is.
            _ = try floorStore.load(walletIndex: request.walletIndex)
            try floorStore.setFullScanPending(walletIndex: request.walletIndex, true)
            Logger.error("Deleting corrupt on-chain store of wallet \(request.walletIndex)", context: Self.context)
            try await core.deleteStore(request.storePath)
        }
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

    /// Reveals every loaded account up to its floor, before the wallet is handed out. It is done at every open and not
    /// only after a store was replaced: a store already at its floor writes nothing, and the app then needs no record
    /// of which store was revealed to which floor.
    private func revealToFloors(_ wallet: any OnchainWalletHandle, walletIndex: Int) async throws -> OnchainRevealFloors {
        try await floorGate.withTurn {
            let floors = try await floorStore.adopt(walletIndex: walletIndex, walletTag: Self.walletTag(wallet))
            for account in try await Self.loadedAccounts(wallet) {
                if let floor = floors.floors[account] {
                    try await Self.reveal(wallet, account, to: floor)
                }
            }
            return floors
        }
    }

    /// Loads an account and reveals it up to its floor in one turn, so that no address comes from it in between.
    private func loadAccount(_ account: OnchainAccount, _ load: (any OnchainWalletHandle) async throws -> Void) async throws {
        try await floorGate.withTurn {
            let open = try requireOpen()
            try await load(open.wallet)
            if let floor = try floorStore.load(walletIndex: open.walletIndex).floors[account] {
                try await Self.reveal(open.wallet, account, to: floor)
            }
        }
    }

    private static func reveal(_ wallet: any OnchainWalletHandle, _ account: OnchainAccount, to index: UInt32) async throws {
        for _ in 0 ..< maxRevealSteps {
            do {
                try await wallet.revealReceiveAddressesToAccount(
                    addressType: account.addressType.core, accountIndex: account.accountIndex, index: index
                )
                return
            } catch let OnchainWalletError.RevealLimitExceeded(maxIndex) {
                try await wallet.revealReceiveAddressesToAccount(
                    addressType: account.addressType.core, accountIndex: account.accountIndex, index: maxIndex
                )
            }
        }
        throw OnchainWalletOpenError.revealLimit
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
    /// The store could not be read and was replaced by a new one, revealed up to the floors.
    var recoveredCorruptStore = false
    /// There was no store although addresses had been handed out, so a new one was made and revealed up to the floors.
    var storeWasMissing = false
    /// The full scan a replaced store still needs. Until it has ended the balance and the transactions are not
    /// complete and no new address is handed out. `sync` runs it.
    var pendingFullScan: OnchainPendingFullScan?
    /// Why the full scan right after the replacement failed.
    var fullScanError: Error?
    /// The floors were lost once, so addresses handed out before that may be handed out again, and a replaced store
    /// is scanned further ahead.
    var floorsIncomplete = false
    /// The watch-only accounts that did not load. The wallet is open without them.
    var failedAccounts: [OnchainAccountLoadFailure] = []
    /// Why the watch-only account records could not be read. The wallet is open without any of them.
    var accountRecordsError: Error?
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
    /// A floor is further ahead than the wallet reveals.
    case revealLimit
}

struct OnchainWalletNotOpen: Error {}

/// No new address is handed out yet: the store replaced one that was lost, and its full scan has not ended. Run
/// `sync`, or `fullScan` with at least `stopGap` (`nil`: bitkit-core's own), and ask again when it succeeded.
struct OnchainWalletFullScanPending: Error, Equatable {
    let stopGap: UInt32?
}

struct OnchainSendAllQuote: Equatable, Sendable {
    let feeSats: UInt64
    /// What arrives at the address.
    let recipientAmountSats: UInt64
    /// Coins that stay in the wallet because each costs more in fee than it holds, and their value.
    let leftOutInputs: UInt32
    let leftOutSats: UInt64
}

/// A full scan the wallet owes before it hands out a new address. `stopGap` is `nil` for bitkit-core's own, 20.
struct OnchainPendingFullScan: Equatable {
    let stopGap: UInt32?

    /// The stop gap that looks as far as both.
    static func wider(_ first: UInt32?, _ second: UInt32?) -> UInt32? {
        let gap = max(first ?? defaultStopGap, second ?? defaultStopGap)
        return gap > defaultStopGap ? gap : nil
    }

    /// Whether a scan with this stop gap looks at least as far as `other`.
    func covers(_ other: OnchainPendingFullScan) -> Bool {
        (stopGap ?? Self.defaultStopGap) >= (other.stopGap ?? Self.defaultStopGap)
    }

    private static let defaultStopGap: UInt32 = 20
}

private struct OpenedWallet {
    let wallet: any OnchainWalletHandle
    let walletIndex: Int
    var pendingFullScan: OnchainPendingFullScan?
}

private struct OpenedStore {
    let wallet: any OnchainWalletHandle
    let recoveredCorruptStore: Bool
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
    let accountRecordsError: Error?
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
