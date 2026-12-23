import BitkitCore
import Combine
import CryptoKit
import Foundation
import LDKNode
import P256K

enum WatchOnlyAccountSetupState: String, Codable {
    case pendingDelivery
    case authorizing
    case active
}

/// The shop an account is shared with: its app, and the seller it sells for.
struct WatchOnlyAccountShop: Equatable {
    /// Lowercase hex.
    let appId: String
    /// z-base-32, without the `pubky` prefix.
    let sellerPubky: String
}

struct WatchOnlyAccountRecord: Codable, Equatable, Identifiable {
    let id: UUID
    let walletIndex: Int
    let accountIndex: UInt32
    let addressType: String
    let xpub: String
    let requestFingerprint: String
    let createdAt: UInt64
    var name: String
    var isTrackingEnabled: Bool
    var setupState: WatchOnlyAccountSetupState
    /// Nil for an account last shared with a server before Paykit v0.2.
    var appId: String?
    var sellerPubky: String?

    var shop: WatchOnlyAccountShop? {
        guard let appId, let sellerPubky else { return nil }
        return WatchOnlyAccountShop(appId: appId, sellerPubky: sellerPubky)
    }

    var derivationPath: String {
        let coinType = Env.network == .bitcoin ? "0" : "1"
        return "m/84'/\(coinType)'/\(accountIndex)'"
    }
}

struct WatchOnlyAccountAuthorizationAttempt: Equatable {
    let accountId: UUID
    fileprivate let token = UUID()
}

enum WatchOnlyAccountError: LocalizedError, Equatable {
    case authorizationAccountMissing
    case authorizationInProgress
    case invalidAccountName
    case invalidExtendedPublicKey

    var errorDescription: String? {
        switch self {
        case .authorizationAccountMissing, .authorizationInProgress:
            t("watch_only_accounts__setup_not_finished")
        case .invalidAccountName:
            t("pubky_auth__watch_only_account_name_error")
        case .invalidExtendedPublicKey:
            t("pubky_auth__watch_only_account_xpub_error")
        }
    }
}

protocol WatchOnlyAccountNodeHandling: AnyObject {
    var currentWalletIndex: Int { get }
    func exportWatchOnlyAccountXpub(accountIndex: UInt32, addressType: LDKNode.AddressType) async throws -> String
    func setWatchOnlyAccountTracking(accountIndex: UInt32, addressType: LDKNode.AddressType, xpub: String, enabled: Bool) async throws
    #if !BITKIT_NOTIFICATION_EXTENSION
        func reconcileWatchOnlyAccountTracking(
            records: [WatchOnlyAccountRecord],
            managedRecords: [WatchOnlyAccountRecord]
        ) async throws
    #endif
}

extension LightningService: WatchOnlyAccountNodeHandling {}

struct WatchOnlyAccountAllocationState: Codable, Equatable {
    var highestAccountIndexByWallet: [String: UInt32] = [:]
    var pendingAccountIndexByRequest: [String: UInt32] = [:]
}

private struct WatchOnlyAccountData: Codable {
    var accounts: [WatchOnlyAccountRecord] = []
    var allocationState = WatchOnlyAccountAllocationState()
    var accountsPendingUnload: [WatchOnlyAccountRecord] = []
}

struct WatchOnlyAccountBackupSnapshot {
    let accounts: [WatchOnlyAccountRecord]
    let allocationState: WatchOnlyAccountAllocationState
}

struct WatchOnlyAccountReconciliationSnapshot {
    let accounts: [WatchOnlyAccountRecord]
    let managedAccounts: [WatchOnlyAccountRecord]
}

enum WatchOnlyAccountStore {
    static let walletBackupDataChangedPublisher = walletBackupDataChangedSubject.eraseToAnyPublisher()

    static let dataKey = "watchOnlyAccountDataV1"

    private static let maximumAccountIndex = UInt32(Int32.max)
    private static let walletBackupDataChangedSubject = PassthroughSubject<Void, Never>()

    static func load(defaults: UserDefaults = .standard) throws -> [WatchOnlyAccountRecord] {
        try loadData(defaults: defaults).accounts.sorted { $0.accountIndex < $1.accountIndex }
    }

    static func enabledAccounts(for walletIndex: Int, defaults: UserDefaults = .standard) throws -> [WatchOnlyAccountRecord] {
        try load(defaults: defaults).filter {
            $0.walletIndex == walletIndex
                && ($0.setupState == .active || $0.setupState == .authorizing)
                && $0.isTrackingEnabled
        }
    }

    static func save(_ records: [WatchOnlyAccountRecord], defaults: UserDefaults = .standard) throws {
        var data = try loadData(defaults: defaults)
        data.accounts = records.sorted { $0.accountIndex < $1.accountIndex }
        data.allocationState.reconcileAccountIndexes(records)
        try saveData(data, defaults: defaults)
    }

    static func backupSnapshot(defaults: UserDefaults = .standard) throws -> WatchOnlyAccountBackupSnapshot {
        let data = try loadData(defaults: defaults)
        return WatchOnlyAccountBackupSnapshot(
            accounts: data.accounts.sorted { $0.accountIndex < $1.accountIndex },
            allocationState: data.allocationState
        )
    }

    static func restore(
        _ records: [WatchOnlyAccountRecord]?,
        allocationState restoredAllocationState: WatchOnlyAccountAllocationState? = nil,
        defaults: UserDefaults = .standard
    ) throws {
        let restoredInput = records ?? []
        let restoredAccounts = sanitizedAccounts(restoredInput)
        var data = (try? loadData(defaults: defaults)) ?? WatchOnlyAccountData()
        let currentAccounts = data.accounts
        let locallyManagedAccounts = uniqueAccounts(currentAccounts + data.accountsPendingUnload)

        let protectedLocalAccounts = sanitizedAccounts(locallyManagedAccounts.filter { localAccount in
            localAccount.setupState == .authorizing
                || shouldPreserveLocalAccount(localAccount, from: restoredAccounts)
        })
        let mergedAccounts = sanitizedAccounts(protectedLocalAccounts + restoredAccounts)
        let mergedManagementKeys = Set(mergedAccounts.map(managementKey))

        data.accountsPendingUnload = uniqueAccounts(currentAccounts + data.accountsPendingUnload)
            .filter { !mergedManagementKeys.contains(managementKey($0)) }
        data.accounts = mergedAccounts

        var localAllocationState = WatchOnlyAccountAllocationState(
            highestAccountIndexByWallet: validHighestAccountIndexes(data.allocationState.highestAccountIndexByWallet),
            pendingAccountIndexByRequest: validPendingAccountIndexes(data.allocationState.pendingAccountIndexByRequest)
        )
        localAllocationState.reconcileAccountIndexes(locallyManagedAccounts)
        localAllocationState.raiseHighWaterMarksForPendingReservations()

        var highestAccountIndexByWallet = localAllocationState.highestAccountIndexByWallet
        for (walletKey, restoredIndex) in validHighestAccountIndexes(
            restoredAllocationState?.highestAccountIndexByWallet ?? [:]
        ) {
            highestAccountIndexByWallet[walletKey] = max(
                highestAccountIndexByWallet[walletKey] ?? 0,
                restoredIndex
            )
        }

        var allocationState = WatchOnlyAccountAllocationState(
            highestAccountIndexByWallet: highestAccountIndexByWallet,
            pendingAccountIndexByRequest: [:]
        )
        allocationState.reconcileAccountIndexes(locallyManagedAccounts + restoredInput + data.accountsPendingUnload)

        let retainedLocalPendingReservations = restoredAllocationState == nil
            ? [:]
            : localAllocationState.pendingAccountIndexByRequest
        allocationState.pendingAccountIndexByRequest = mergedPendingAccountIndexes(
            accounts: mergedAccounts,
            blockedAccounts: data.accountsPendingUnload,
            localPendingAccountIndexes: retainedLocalPendingReservations,
            restoredPendingAccountIndexes: restoredAllocationState?.pendingAccountIndexByRequest ?? [:],
            localHighestAccountIndexByWallet: localAllocationState.highestAccountIndexByWallet
        )
        allocationState.raiseHighWaterMarksForPendingReservations()

        data.allocationState = allocationState
        try saveData(data, defaults: defaults)
    }

    /// Raises each wallet's highest account index to another device's, so neither hands out an index the other used.
    static func raiseHighestAccountIndexes(_ indexes: [String: UInt32], defaults: UserDefaults = .standard) throws {
        var data = try loadData(defaults: defaults)
        let raised = validHighestAccountIndexes(indexes).filter { $0.value > data.allocationState.highestAccountIndexByWallet[$0.key] ?? 0 }
        guard !raised.isEmpty else { return }
        data.allocationState.highestAccountIndexByWallet.merge(raised) { max($0, $1) }
        try saveData(data, defaults: defaults)
    }

    static func reconciliationSnapshot(defaults: UserDefaults = .standard) throws -> WatchOnlyAccountReconciliationSnapshot {
        let data = try loadData(defaults: defaults)
        return WatchOnlyAccountReconciliationSnapshot(
            accounts: data.accounts.sorted { $0.accountIndex < $1.accountIndex },
            managedAccounts: uniqueAccounts(data.accounts + data.accountsPendingUnload)
        )
    }

    static func finishReconciliation(walletIndex: Int, defaults: UserDefaults = .standard) throws {
        var data = try loadData(defaults: defaults)
        guard data.accountsPendingUnload.contains(where: { $0.walletIndex == walletIndex }) else { return }
        data.accountsPendingUnload = data.accountsPendingUnload.filter { $0.walletIndex != walletIndex }
        try saveData(data, defaults: defaults)
    }

    static func reserveAccountIndex(walletIndex: Int, requestFingerprint: String, defaults: UserDefaults = .standard) throws -> UInt32 {
        var data = try loadData(defaults: defaults)
        data.allocationState.highestAccountIndexByWallet = data.allocationState.highestAccountIndexByWallet.filter {
            isValidAccountIndex($0.value)
        }
        data.allocationState.pendingAccountIndexByRequest = data.allocationState.pendingAccountIndexByRequest.filter {
            isValidAccountIndex($0.value)
        }
        let requestKey = allocationRequestKey(walletIndex: walletIndex, requestFingerprint: requestFingerprint)
        if let pendingAccountIndex = data.allocationState.pendingAccountIndexByRequest[requestKey] {
            return pendingAccountIndex
        }

        let walletKey = String(walletIndex)
        let highestPersistedAccountIndex = data.accounts
            .filter { $0.walletIndex == walletIndex && isValidAccountIndex($0.accountIndex) }
            .map(\.accountIndex)
            .max() ?? 0
        let highestAccountIndex = max(
            data.allocationState.highestAccountIndexByWallet[walletKey] ?? 0,
            highestPersistedAccountIndex
        )
        guard highestAccountIndex < maximumAccountIndex else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }

        let accountIndex = highestAccountIndex + 1
        data.allocationState.highestAccountIndexByWallet[walletKey] = accountIndex
        data.allocationState.pendingAccountIndexByRequest[requestKey] = accountIndex
        try saveData(data, defaults: defaults)
        return accountIndex
    }

    static func markSetupActive(id: UUID, defaults: UserDefaults = .standard) throws -> [WatchOnlyAccountRecord] {
        var data = try loadData(defaults: defaults)
        guard let index = data.accounts.firstIndex(where: { $0.id == id }) else {
            throw WatchOnlyAccountError.authorizationAccountMissing
        }

        data.accounts[index].setupState = .active
        data.accounts[index].isTrackingEnabled = true
        let record = data.accounts[index]
        data.allocationState.pendingAccountIndexByRequest.removeValue(
            forKey: allocationRequestKey(walletIndex: record.walletIndex, requestFingerprint: record.requestFingerprint)
        )
        try saveData(data, defaults: defaults)
        return data.accounts.sorted { $0.accountIndex < $1.accountIndex }
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: dataKey)
    }

    private static func loadData(defaults: UserDefaults) throws -> WatchOnlyAccountData {
        guard let encoded = defaults.data(forKey: dataKey) else { return WatchOnlyAccountData() }
        return try JSONDecoder().decode(WatchOnlyAccountData.self, from: encoded)
    }

    private static func saveData(_ data: WatchOnlyAccountData, defaults: UserDefaults) throws {
        try defaults.set(JSONEncoder().encode(data), forKey: dataKey)
        walletBackupDataChangedSubject.send()
    }

    private static func allocationRequestKey(walletIndex: Int, requestFingerprint: String) -> String {
        "\(walletIndex):\(requestFingerprint)"
    }

    private static func walletIndex(fromAllocationRequestKey requestKey: String) -> Int? {
        guard let separatorIndex = requestKey.firstIndex(of: ":"),
              separatorIndex != requestKey.startIndex,
              requestKey.index(after: separatorIndex) != requestKey.endIndex,
              let walletIndex = Int(requestKey[..<separatorIndex]),
              walletIndex >= 0
        else { return nil }
        return walletIndex
    }

    private static func allocationSlotKey(walletIndex: Int, accountIndex: UInt32) -> String {
        "\(walletIndex):\(accountIndex)"
    }

    private static func isValidAccountIndex(_ accountIndex: UInt32) -> Bool {
        accountIndex > 0 && accountIndex <= maximumAccountIndex
    }

    private static func validHighestAccountIndexes(_ indexes: [String: UInt32]) -> [String: UInt32] {
        indexes.reduce(into: [:]) { result, entry in
            guard let walletIndex = Int(entry.key),
                  walletIndex >= 0,
                  isValidAccountIndex(entry.value)
            else { return }
            let walletKey = String(walletIndex)
            result[walletKey] = max(result[walletKey] ?? 0, entry.value)
        }
    }

    private static func validPendingAccountIndexes(_ indexes: [String: UInt32]) -> [String: UInt32] {
        indexes.filter {
            isValidAccountIndex($0.value) && walletIndex(fromAllocationRequestKey: $0.key) != nil
        }
    }

    private static func mergedPendingAccountIndexes(
        accounts: [WatchOnlyAccountRecord],
        blockedAccounts: [WatchOnlyAccountRecord],
        localPendingAccountIndexes: [String: UInt32],
        restoredPendingAccountIndexes: [String: UInt32],
        localHighestAccountIndexByWallet: [String: UInt32]
    ) -> [String: UInt32] {
        let activeSlots = Set(accounts.filter { $0.setupState == .active }.map {
            allocationSlotKey(walletIndex: $0.walletIndex, accountIndex: $0.accountIndex)
        })
        let blockedSlots = Set(blockedAccounts.map {
            allocationSlotKey(walletIndex: $0.walletIndex, accountIndex: $0.accountIndex)
        })
        var pendingAccountIndexes: [String: UInt32] = [:]
        var reservedSlots = Set<String>()

        func reserve(requestKey: String, accountIndex: UInt32, allowsHistoricalIndex: Bool) {
            guard pendingAccountIndexes[requestKey] == nil,
                  isValidAccountIndex(accountIndex),
                  let walletIndex = walletIndex(fromAllocationRequestKey: requestKey)
            else { return }
            let slot = allocationSlotKey(walletIndex: walletIndex, accountIndex: accountIndex)
            guard !reservedSlots.contains(slot),
                  !activeSlots.contains(slot),
                  !blockedSlots.contains(slot),
                  allowsHistoricalIndex || accountIndex > (localHighestAccountIndexByWallet[String(walletIndex)] ?? 0)
            else { return }
            pendingAccountIndexes[requestKey] = accountIndex
            reservedSlots.insert(slot)
        }

        for account in accounts where account.setupState != .active {
            reserve(
                requestKey: allocationRequestKey(
                    walletIndex: account.walletIndex,
                    requestFingerprint: account.requestFingerprint
                ),
                accountIndex: account.accountIndex,
                allowsHistoricalIndex: true
            )
        }
        for (requestKey, accountIndex) in localPendingAccountIndexes.sorted(by: { $0.key < $1.key }) {
            reserve(requestKey: requestKey, accountIndex: accountIndex, allowsHistoricalIndex: true)
        }
        for (requestKey, accountIndex) in restoredPendingAccountIndexes.sorted(by: { $0.key < $1.key }) {
            reserve(requestKey: requestKey, accountIndex: accountIndex, allowsHistoricalIndex: false)
        }

        return pendingAccountIndexes
    }

    private static func sanitizedAccounts(_ accounts: [WatchOnlyAccountRecord]) -> [WatchOnlyAccountRecord] {
        var ids = Set<UUID>()
        var managementKeys = Set<String>()
        var incompleteRequestKeys = Set<String>()
        var sanitized: [WatchOnlyAccountRecord] = []

        for input in accounts where isUsableAccount(input) {
            let account = normalizedTrackingState(input)
            let accountManagementKey = managementKey(account)
            let requestKey = allocationRequestKey(
                walletIndex: account.walletIndex,
                requestFingerprint: account.requestFingerprint
            )
            guard !ids.contains(account.id),
                  !managementKeys.contains(accountManagementKey),
                  account.setupState == .active || !incompleteRequestKeys.contains(requestKey)
            else { continue }
            ids.insert(account.id)
            managementKeys.insert(accountManagementKey)
            if account.setupState != .active {
                incompleteRequestKeys.insert(requestKey)
            }
            sanitized.append(account)
        }

        return sanitized.sorted {
            ($0.walletIndex, $0.accountIndex, $0.createdAt) < ($1.walletIndex, $1.accountIndex, $1.createdAt)
        }
    }

    private static func uniqueAccounts(_ accounts: [WatchOnlyAccountRecord]) -> [WatchOnlyAccountRecord] {
        var managementKeys = Set<String>()
        return accounts.filter { managementKeys.insert(managementKey($0)).inserted }.sorted {
            ($0.walletIndex, $0.accountIndex) < ($1.walletIndex, $1.accountIndex)
        }
    }

    private static func isUsableAccount(_ account: WatchOnlyAccountRecord) -> Bool {
        account.walletIndex >= 0
            && isValidAccountIndex(account.accountIndex)
            && account.addressType == LDKNode.AddressType.nativeSegwit.stringValue
            && (try? WatchOnlyAccountClaimCodec.serializedXpub(account.xpub)) != nil
    }

    private static func normalizedTrackingState(_ account: WatchOnlyAccountRecord) -> WatchOnlyAccountRecord {
        var account = account
        switch account.setupState {
        case .pendingDelivery:
            account.isTrackingEnabled = false
        case .authorizing:
            account.isTrackingEnabled = true
        case .active:
            break
        }
        return account
    }

    private static func shouldPreserveLocalAccount(
        _ localAccount: WatchOnlyAccountRecord,
        from restoredAccounts: [WatchOnlyAccountRecord]
    ) -> Bool {
        let conflicts = restoredAccounts.filter {
            $0.id == localAccount.id || managementKey($0) == managementKey(localAccount)
        }
        guard !conflicts.isEmpty else { return false }
        if conflicts.contains(where: { !hasSameOwner(localAccount, $0) }) {
            return true
        }
        return localAccount.setupState == .active
            && conflicts.allSatisfy { $0.setupState != .active }
    }

    private static func hasSameOwner(_ lhs: WatchOnlyAccountRecord, _ rhs: WatchOnlyAccountRecord) -> Bool {
        managementKey(lhs) == managementKey(rhs)
            && lhs.requestFingerprint == rhs.requestFingerprint
            && lhs.xpub == rhs.xpub
    }

    private static func managementKey(_ account: WatchOnlyAccountRecord) -> String {
        "\(account.walletIndex):\(account.addressType):\(account.accountIndex)"
    }
}

private extension WatchOnlyAccountAllocationState {
    mutating func reconcileAccountIndexes(_ accounts: [WatchOnlyAccountRecord]) {
        let validWalletAccounts = accounts.filter { $0.walletIndex >= 0 }
        for (walletIndex, walletAccounts) in Dictionary(grouping: validWalletAccounts, by: \WatchOnlyAccountRecord.walletIndex) {
            guard let accountIndex = walletAccounts.map(\.accountIndex).filter({
                $0 > 0 && $0 <= UInt32(Int32.max)
            }).max() else { continue }
            let walletKey = String(walletIndex)
            highestAccountIndexByWallet[walletKey] = max(highestAccountIndexByWallet[walletKey] ?? 0, accountIndex)
        }
    }

    mutating func raiseHighWaterMarksForPendingReservations() {
        for (requestKey, accountIndex) in pendingAccountIndexByRequest {
            guard let separatorIndex = requestKey.firstIndex(of: ":"),
                  let walletIndex = Int(requestKey[..<separatorIndex]),
                  walletIndex >= 0,
                  accountIndex > 0,
                  accountIndex <= UInt32(Int32.max)
            else { continue }
            let walletKey = String(walletIndex)
            highestAccountIndexByWallet[walletKey] = max(highestAccountIndexByWallet[walletKey] ?? 0, accountIndex)
        }
    }
}

final class WatchOnlyAccountLifecycleCoordinator: @unchecked Sendable {
    static let shared = WatchOnlyAccountLifecycleCoordinator()

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let stateLock = NSLock()
    private let onWaiterQueued: (@Sendable () -> Void)?
    private var isLocked = false
    private var waiters: [Waiter] = []

    init(onWaiterQueued: (@Sendable () -> Void)? = nil) {
        self.onWaiterQueued = onWaiterQueued
    }

    func withLock<T>(_ operation: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async throws {
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                stateLock.lock()
                if Task.isCancelled {
                    stateLock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if isLocked {
                    waiters.append(Waiter(id: waiterId, continuation: continuation))
                    stateLock.unlock()
                    onWaiterQueued?()
                } else {
                    isLocked = true
                    stateLock.unlock()
                    continuation.resume()
                }
            }
        } onCancel: {
            cancelWaiter(id: waiterId)
        }
    }

    private func cancelWaiter(id: UUID) {
        stateLock.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            stateLock.unlock()
            return
        }
        let waiter = waiters.remove(at: index)
        stateLock.unlock()
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        stateLock.lock()
        if waiters.isEmpty {
            isLocked = false
            stateLock.unlock()
        } else {
            let next = waiters.removeFirst()
            stateLock.unlock()
            next.continuation.resume()
        }
    }
}

@Observable
@MainActor
final class WatchOnlyAccountManager {
    static let shared = WatchOnlyAccountManager()
    private static let companionClaimQueryParameter = "x-bitkit-claim"

    private(set) var accounts: [WatchOnlyAccountRecord]

    private let defaults: UserDefaults
    private let lifecycleCoordinator: WatchOnlyAccountLifecycleCoordinator
    private let node: WatchOnlyAccountNodeHandling
    private var activeAuthorizationAttempt: WatchOnlyAccountAuthorizationAttempt?
    private var preservesAuthorizingStateOnFailure = false

    init(
        defaults: UserDefaults = .standard,
        lifecycleCoordinator: WatchOnlyAccountLifecycleCoordinator = .shared,
        node: WatchOnlyAccountNodeHandling = LightningService.shared
    ) {
        self.defaults = defaults
        self.lifecycleCoordinator = lifecycleCoordinator
        self.node = node
        do {
            accounts = try WatchOnlyAccountStore.load(defaults: defaults)
        } catch {
            accounts = []
            Logger.error("Failed to load watch-only account state: \(error)", context: "WatchOnlyAccountManager")
        }
    }

    func accounts(for walletIndex: Int) -> [WatchOnlyAccountRecord] {
        accounts.filter { $0.walletIndex == walletIndex }
    }

    func prepareUnsignedClaim(authUrl: String, name: String) async throws -> (WatchOnlyAccountRecord, Data) {
        let normalizedName = try Self.normalizedName(name)
        let fingerprint = Self.requestFingerprint(authUrl)
        return try await prepareUnsignedClaim(
            normalizedName: normalizedName,
            fingerprint: fingerprint,
            walletIndex: node.currentWalletIndex
        )
    }

    private func prepareUnsignedClaim(
        normalizedName: String,
        fingerprint: String,
        walletIndex: Int
    ) async throws -> (WatchOnlyAccountRecord, Data) {
        try await lifecycleCoordinator.withLock {
            if let existingIndex = accounts.firstIndex(where: {
                $0.walletIndex == walletIndex
                    && $0.requestFingerprint == fingerprint
                    && $0.setupState != .active
            }) {
                if accounts[existingIndex].name != normalizedName {
                    accounts[existingIndex].name = normalizedName
                    try persist()
                }
                let refreshed = accounts[existingIndex]
                return try (refreshed, WatchOnlyAccountClaimCodec.encode(record: refreshed))
            }

            let accountIndex = try WatchOnlyAccountStore.reserveAccountIndex(
                walletIndex: walletIndex,
                requestFingerprint: fingerprint,
                defaults: defaults
            )
            let addressType = LDKNode.AddressType.nativeSegwit
            let xpub = try await node.exportWatchOnlyAccountXpub(accountIndex: accountIndex, addressType: addressType)
            let record = WatchOnlyAccountRecord(
                id: UUID(),
                walletIndex: walletIndex,
                accountIndex: accountIndex,
                addressType: addressType.stringValue,
                xpub: xpub,
                requestFingerprint: fingerprint,
                createdAt: UInt64(Date().timeIntervalSince1970 * 1000),
                name: normalizedName,
                isTrackingEnabled: false,
                setupState: .pendingDelivery
            )

            accounts.append(record)
            try persist()
            return try (record, WatchOnlyAccountClaimCodec.encode(record: record))
        }
    }

    /// The account whose setup for this request, or for this shop with an earlier link, has not finished. Approving the shop
    /// goes on with that account. An earlier link's counts only if the shop may have it.
    func unfinishedAccount(authUrl: String, shop: WatchOnlyAccountShop) -> WatchOnlyAccountRecord? {
        let fingerprint = Self.requestFingerprint(authUrl)
        let unfinished = accounts(for: node.currentWalletIndex).filter { $0.setupState != .active }
        return unfinished.first { $0.requestFingerprint == fingerprint }
            ?? unfinished.first { $0.shop == shop && $0.setupState == .authorizing }
    }

    /// The accounts of the current wallet that a shop can be given again.
    var reusableAccounts: [WatchOnlyAccountRecord] {
        accounts(for: node.currentWalletIndex).filter { $0.setupState == .active }
    }

    /// The account to share with a shop again, unless the user picks another.
    func reusableAccount(of shop: WatchOnlyAccountShop) -> WatchOnlyAccountRecord? {
        reusableAccounts.first { $0.shop == shop }
    }

    func currentAccount(id: UUID) -> WatchOnlyAccountRecord? {
        accounts(for: node.currentWalletIndex).first { $0.id == id }
    }

    /// Saves which shop an account is shared with, so that shop's next link finds it, and then shares it. No other account
    /// keeps the shop. When `share` fails, the accounts get their earlier shops back; only one whose setup hasn't finished
    /// keeps the new shop, since it goes on with that shop's next link.
    func setShop(_ shop: WatchOnlyAccountShop, id: UUID, share: () async throws -> Void) async throws {
        let earlier = try await lifecycleCoordinator.withLock {
            guard currentAccount(id: id) != nil else { throw WatchOnlyAccountError.authorizationAccountMissing }
            let changed = accounts(for: node.currentWalletIndex).filter { $0.id == id || $0.shop == shop }
            try saveShops(changed.map { ($0.id, $0.id == id ? shop : nil) })
            return changed
        }
        do {
            try await share()
        } catch {
            do {
                // In its own task, so that it also runs when the caller's was cancelled.
                try await Task { @MainActor in
                    try await lifecycleCoordinator.withLock {
                        try saveShops(earlier.filter { $0.id != id || $0.setupState == .active }.map { ($0.id, $0.shop) })
                    }
                }.value
            } catch {
                Logger.error("Failed to restore the shops of the accounts: \(error)", context: "WatchOnlyAccountManager")
            }
            throw error
        }
    }

    private func saveShops(_ shops: [(id: UUID, shop: WatchOnlyAccountShop?)]) throws {
        let previous = accounts
        for (id, shop) in shops {
            guard let index = accounts.firstIndex(where: { $0.id == id }) else { continue }
            accounts[index].appId = shop?.appId
            accounts[index].sellerPubky = shop?.sellerPubky
        }
        guard accounts != previous else { return }
        do {
            try persist()
        } catch {
            accounts = previous
            throw error
        }
    }

    /// Finishes the setup of the account given to a shop whose approval completed after its own call ended.
    /// - Parameter newerLink: A newer link of the shop, when the approval was an earlier one. The account that was set up for it
    ///   waits for its own approval.
    func finishSetup(shop: WatchOnlyAccountShop, exceptFor newerLink: String? = nil) async throws {
        let newerFingerprint = newerLink.map(Self.requestFingerprint)
        try await lifecycleCoordinator.withLock {
            for account in accounts(for: node.currentWalletIndex)
                where account.shop == shop && account.setupState == .authorizing && account.requestFingerprint != newerFingerprint
            {
                accounts = try WatchOnlyAccountStore.markSetupActive(id: account.id, defaults: defaults)
            }
        }
    }

    /// The active account of the current wallet that the user chose to share again when re-approving a server.
    func reusableAccount(id: UUID) async throws -> WatchOnlyAccountRecord {
        try await lifecycleCoordinator.withLock {
            let walletIndex = node.currentWalletIndex
            guard let record = accounts.first(where: {
                $0.id == id && $0.walletIndex == walletIndex && $0.setupState == .active
            }) else {
                throw WatchOnlyAccountError.authorizationAccountMissing
            }
            return record
        }
    }

    /// Tracks a reused account before its claim is sent, failing when it is no longer active on this wallet.
    /// The store can say tracked while the node lost the account, so the node is always asked to track it.
    func trackReusedAccount(id: UUID) async throws {
        try await lifecycleCoordinator.withLock {
            let walletIndex = node.currentWalletIndex
            guard let index = accounts.firstIndex(where: {
                $0.id == id && $0.walletIndex == walletIndex && $0.setupState == .active
            }) else {
                throw WatchOnlyAccountError.authorizationAccountMissing
            }
            let record = accounts[index]
            guard let addressType = LDKNode.AddressType.from(string: record.addressType) else {
                throw WatchOnlyAccountError.invalidExtendedPublicKey
            }
            try await node.setWatchOnlyAccountTracking(
                accountIndex: record.accountIndex,
                addressType: addressType,
                xpub: record.xpub,
                enabled: true
            )
            guard !record.isTrackingEnabled else { return }
            accounts[index].isTrackingEnabled = true
            do {
                try persist()
            } catch {
                accounts[index].isTrackingEnabled = false
                try? await node.setWatchOnlyAccountTracking(
                    accountIndex: record.accountIndex,
                    addressType: addressType,
                    xpub: record.xpub,
                    enabled: false
                )
                throw error
            }
        }
    }

    func acquireSetupAuthorizationAttempt(id: UUID) throws -> WatchOnlyAccountAuthorizationAttempt {
        guard activeAuthorizationAttempt == nil else {
            throw WatchOnlyAccountError.authorizationInProgress
        }
        let attempt = WatchOnlyAccountAuthorizationAttempt(accountId: id)
        activeAuthorizationAttempt = attempt
        preservesAuthorizingStateOnFailure = accounts.first(where: { $0.id == id })?.setupState == .authorizing
        return attempt
    }

    func beginSetupAuthorization(attempt: WatchOnlyAccountAuthorizationAttempt) async throws {
        try requireActiveAuthorizationAttempt(attempt)
        try await lifecycleCoordinator.withLock {
            try requireActiveAuthorizationAttempt(attempt)
            guard let record = accounts.first(where: { $0.id == attempt.accountId && $0.setupState != .active }) else {
                throw WatchOnlyAccountError.authorizationAccountMissing
            }
            preservesAuthorizingStateOnFailure = preservesAuthorizingStateOnFailure || record.setupState == .authorizing
            guard let addressType = LDKNode.AddressType.from(string: record.addressType) else {
                throw WatchOnlyAccountError.invalidExtendedPublicKey
            }

            try await node.setWatchOnlyAccountTracking(
                accountIndex: record.accountIndex,
                addressType: addressType,
                xpub: record.xpub,
                enabled: true
            )
            guard let currentIndex = accounts.firstIndex(where: { $0.id == attempt.accountId && $0.setupState != .active }) else {
                try? await node.setWatchOnlyAccountTracking(
                    accountIndex: record.accountIndex,
                    addressType: addressType,
                    xpub: record.xpub,
                    enabled: false
                )
                throw WatchOnlyAccountError.authorizationAccountMissing
            }
            accounts[currentIndex].setupState = .authorizing
            accounts[currentIndex].isTrackingEnabled = true
            do {
                try persist()
            } catch {
                if let rollbackIndex = accounts.firstIndex(where: { $0.id == attempt.accountId }) {
                    accounts[rollbackIndex].setupState = failureSetupState
                    accounts[rollbackIndex].isTrackingEnabled = isTrackingEnabledOnFailure
                }
                try? await node.setWatchOnlyAccountTracking(
                    accountIndex: record.accountIndex,
                    addressType: addressType,
                    xpub: record.xpub,
                    enabled: isTrackingEnabledOnFailure
                )
                throw error
            }
        }
    }

    func finishSetupAuthorizationAttempt(_ attempt: WatchOnlyAccountAuthorizationAttempt) {
        guard activeAuthorizationAttempt == attempt else { return }
        activeAuthorizationAttempt = nil
        preservesAuthorizingStateOnFailure = false
    }

    func cancelSetupAuthorization(attempt: WatchOnlyAccountAuthorizationAttempt) async throws {
        try requireActiveAuthorizationAttempt(attempt)
        try await Task { @MainActor in
            try await lifecycleCoordinator.withLock {
                try requireActiveAuthorizationAttempt(attempt)
                guard let index = accounts.firstIndex(where: { $0.id == attempt.accountId && $0.setupState != .active }) else { return }
                let record = accounts[index]
                guard let addressType = LDKNode.AddressType.from(string: record.addressType) else {
                    throw WatchOnlyAccountError.invalidExtendedPublicKey
                }

                try await node.setWatchOnlyAccountTracking(
                    accountIndex: record.accountIndex,
                    addressType: addressType,
                    xpub: record.xpub,
                    enabled: isTrackingEnabledOnFailure
                )
                accounts[index].setupState = failureSetupState
                accounts[index].isTrackingEnabled = isTrackingEnabledOnFailure
                do {
                    try persist()
                } catch {
                    if let rollbackIndex = accounts.firstIndex(where: { $0.id == attempt.accountId }) {
                        accounts[rollbackIndex].setupState = record.setupState
                        accounts[rollbackIndex].isTrackingEnabled = record.isTrackingEnabled
                    }
                    try? await node.setWatchOnlyAccountTracking(
                        accountIndex: record.accountIndex,
                        addressType: addressType,
                        xpub: record.xpub,
                        enabled: record.isTrackingEnabled
                    )
                    throw error
                }
            }
        }.value
    }

    func markSetupActive(attempt: WatchOnlyAccountAuthorizationAttempt) async throws {
        try requireActiveAuthorizationAttempt(attempt)
        try await Task { @MainActor in
            try await lifecycleCoordinator.withLock {
                try requireActiveAuthorizationAttempt(attempt)
                guard accounts.contains(where: { $0.id == attempt.accountId }) else {
                    throw WatchOnlyAccountError.authorizationAccountMissing
                }
                accounts = try WatchOnlyAccountStore.markSetupActive(id: attempt.accountId, defaults: defaults)
            }
        }.value
    }

    private func requireActiveAuthorizationAttempt(_ attempt: WatchOnlyAccountAuthorizationAttempt) throws {
        guard activeAuthorizationAttempt == attempt else {
            throw WatchOnlyAccountError.authorizationInProgress
        }
    }

    private var failureSetupState: WatchOnlyAccountSetupState {
        preservesAuthorizingStateOnFailure ? .authorizing : .pendingDelivery
    }

    private var isTrackingEnabledOnFailure: Bool {
        preservesAuthorizingStateOnFailure
    }

    func rename(id: UUID, name: String) async throws {
        let normalizedName = try Self.normalizedName(name)
        try await lifecycleCoordinator.withLock {
            guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
            accounts[index].name = normalizedName
            try persist()
        }
    }

    func setTrackingEnabled(id: UUID, enabled: Bool) async throws {
        try await lifecycleCoordinator.withLock {
            guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
            let record = accounts[index]
            guard record.setupState == .active, record.isTrackingEnabled != enabled else { return }
            guard let addressType = LDKNode.AddressType.from(string: record.addressType) else {
                throw WatchOnlyAccountError.invalidExtendedPublicKey
            }

            try await node.setWatchOnlyAccountTracking(
                accountIndex: record.accountIndex,
                addressType: addressType,
                xpub: record.xpub,
                enabled: enabled
            )
            guard let currentIndex = accounts.firstIndex(where: { $0.id == id && $0.setupState == .active }) else {
                try? await node.setWatchOnlyAccountTracking(
                    accountIndex: record.accountIndex,
                    addressType: addressType,
                    xpub: record.xpub,
                    enabled: !enabled
                )
                return
            }
            let wasTrackingEnabled = accounts[currentIndex].isTrackingEnabled
            accounts[currentIndex].isTrackingEnabled = enabled
            do {
                try persist()
            } catch {
                if let rollbackIndex = accounts.firstIndex(where: { $0.id == id }) {
                    accounts[rollbackIndex].isTrackingEnabled = wasTrackingEnabled
                }
                try? await node.setWatchOnlyAccountTracking(
                    accountIndex: record.accountIndex,
                    addressType: addressType,
                    xpub: record.xpub,
                    enabled: !enabled
                )
                throw error
            }
        }
    }

    func restore(
        _ records: [WatchOnlyAccountRecord]?,
        allocationState: WatchOnlyAccountAllocationState?
    ) async throws {
        try await lifecycleCoordinator.withLock {
            try WatchOnlyAccountStore.restore(records, allocationState: allocationState, defaults: defaults)
            try reloadFromStore()
        }
    }

    func reload() async throws {
        try await lifecycleCoordinator.withLock {
            try reloadFromStore()
        }
    }

    func clear() async throws {
        try await Task { @MainActor in
            try await lifecycleCoordinator.withLock {
                WatchOnlyAccountStore.clear(defaults: defaults)
                accounts = []
            }
        }.value
    }

    #if !BITKIT_NOTIFICATION_EXTENSION
        func reconciliationSnapshot() async throws -> WatchOnlyAccountReconciliationSnapshot {
            try await lifecycleCoordinator.withLock {
                try WatchOnlyAccountStore.reconciliationSnapshot(defaults: defaults)
            }
        }

        func reconcileTracking() async throws {
            try await lifecycleCoordinator.withLock {
                let snapshot = try WatchOnlyAccountStore.reconciliationSnapshot(defaults: defaults)
                try await node.reconcileWatchOnlyAccountTracking(
                    records: snapshot.accounts,
                    managedRecords: snapshot.managedAccounts
                )
                try WatchOnlyAccountStore.finishReconciliation(walletIndex: node.currentWalletIndex, defaults: defaults)
            }
        }
    #endif

    private func reloadFromStore() throws {
        accounts = try WatchOnlyAccountStore.load(defaults: defaults)
    }

    private func persist() throws {
        accounts.sort { $0.accountIndex < $1.accountIndex }
        try WatchOnlyAccountStore.save(accounts, defaults: defaults)
    }

    private static func normalizedName(_ name: String) throws -> String {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized.count <= 64 else {
            throw WatchOnlyAccountError.invalidAccountName
        }
        return normalized
    }

    private static func requestFingerprint(_ authUrl: String) -> String {
        guard let components = URLComponents(string: authUrl),
              let scheme = components.scheme,
              let host = components.host,
              let relay = singleQueryValue(named: "relay", in: components),
              let secret = singleQueryValue(named: "secret", in: components),
              let capabilities = singleQueryValue(named: "caps", in: components),
              let claim = singleQueryValue(named: companionClaimQueryParameter, in: components)
        else {
            return Data(SHA256.hash(data: Data(authUrl.utf8))).base64EncodedString()
        }
        let fingerprintSource = [
            scheme.lowercased(),
            host.lowercased(),
            components.path,
            relay,
            secret,
            capabilities,
            claim,
        ].joined(separator: "\0")
        return Data(SHA256.hash(data: Data(fingerprintSource.utf8))).base64EncodedString()
    }

    private static func singleQueryValue(named name: String, in components: URLComponents) -> String? {
        let values = components.queryItems?.filter { $0.name == name }.compactMap(\.value) ?? []
        guard values.count == 1, !values[0].isEmpty else { return nil }
        return values[0]
    }
}

enum WatchOnlyAccountClaimCodec {
    static let version: UInt8 = 1
    static let nativeSegwitAddressType: UInt8 = 0
    static let serializedXpubLength = 78
    static let payloadLength = 1 + 4 + 1 + serializedXpubLength

    static func encode(record: WatchOnlyAccountRecord) throws -> Data {
        guard record.addressType == LDKNode.AddressType.nativeSegwit.stringValue else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }

        let rawXpub = try serializedXpub(record.xpub)
        var claim = Data([version])
        claim.append(contentsOf: withUnsafeBytes(of: record.accountIndex.bigEndian, Array.init))
        claim.append(nativeSegwitAddressType)
        claim.append(rawXpub)
        return claim
    }

    /// Decode a BIP32 extended public key into its canonical 78-byte payload.
    ///
    /// This used to call `BitkitCore.serializedExtendedPubkey`, but that symbol only ever shipped
    /// in bitkit-core v0.4.2, a tag cut from a branch that never merged to bitkit-core `master`,
    /// so no later release (0.4.3, any 0.5.x, or master) contains it. Depending on it pinned this
    /// repo to a dead-end tag and blocked every bitkit-core upgrade. Decoding locally removes that
    /// constraint.
    ///
    /// TODO: revert to `BitkitCore.serializedExtendedPubkey` once bitkit-core lands
    /// `dd99b46d "feat: expose serialized extended public keys"` on `master` and cuts a release
    /// that carries `serializedExtendedPubkey`. Delete this decoder and its helpers at that point;
    /// the `testSerializedXpub*` cases pin the behaviour either way.
    static func serializedXpub(_ xpub: String) throws -> Data {
        guard xpub.count > 4 else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }

        let payload = try base58CheckDecode(xpub)
        guard payload.count == serializedXpubLength else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }

        // A BIP32 xpub is version(4) ‖ depth(1) ‖ fingerprint(4) ‖ child(4) ‖ chaincode(32) ‖ key(33).
        guard xpubVersionBytes.contains(Array(payload.prefix(4))) else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }

        // Reject anything whose key is not a point on the curve, matching rust-bitcoin's Xpub parse.
        let compressedKey = payload.suffix(33)
        guard isValidCompressedPublicKey(compressedKey) else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }

        return payload
    }

    /// The BIP32 public-key versions rust-bitcoin's `Xpub::decode` accepts — mainnet `xpub` and the
    /// shared testnet/regtest/signet `tpub`. It fails anything else with `UnknownVersion`, so a
    /// SLIP-132 `ypub`/`zpub`/`vpub` (or an `xprv`, whose key byte is 0x00) was already rejected by
    /// the core FFI this decoder replaced. Checking here keeps that contract: without it a
    /// wrong-version key decodes cleanly and only fails later, at the counterparty.
    private static let xpubVersionBytes: Set<[UInt8]> = [
        [0x04, 0x88, 0xB2, 0x1E],
        [0x04, 0x35, 0x87, 0xCF],
    ]

    private static let testnetXpubVersion: [UInt8] = [0x04, 0x35, 0x87, 0xCF]

    /// The account xpub in a bitkit-core `deriveOnchainDescriptor` result, with the version bytes ldk-node uses for
    /// `network`. bitkit-core always serializes with mainnet `xpub` bytes; ldk-node's
    /// `exportOnchainWalletAccountXpub` uses `tpub` on every test network, and `addOnchainWalletAccount` compares
    /// the strings exactly.
    static func accountXpub(fromDescriptor descriptor: String, network: LDKNode.Network) throws -> String {
        guard let start = descriptor.firstIndex(of: "]") else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }
        let key = descriptor[descriptor.index(after: start)...].prefix { $0 != "/" }
        guard key.hasPrefix("xpub") else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }
        let xpub = String(key)
        guard network != .bitcoin else {
            return xpub
        }

        let payload = try base58CheckDecode(xpub)
        guard payload.count == serializedXpubLength else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }
        return base58CheckEncode(Data(testnetXpubVersion) + payload.dropFirst(4))
    }

    private static func base58CheckEncode(_ payload: Data) -> String {
        let checksum = Data(SHA256.hash(data: Data(SHA256.hash(data: payload)))).prefix(4)
        let bytes = [UInt8](payload + checksum)
        var digits: [UInt8] = [0]
        for byte in bytes {
            var carry = Int(byte)
            for index in digits.indices.reversed() {
                carry += Int(digits[index]) << 8
                digits[index] = UInt8(carry % 58)
                carry /= 58
            }
            while carry > 0 {
                digits.insert(UInt8(carry % 58), at: 0)
                carry /= 58
            }
        }
        let leadingZeros = bytes.prefix { $0 == 0 }.count
        let significant = digits.drop { $0 == 0 }
        let encoded = [UInt8](repeating: base58Alphabet[0], count: leadingZeros) + significant.map { base58Alphabet[Int($0)] }
        return String(decoding: encoded, as: UTF8.self)
    }

    private static let base58Alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)

    private static func base58CheckDecode(_ string: String) throws -> Data {
        let decoded = try base58Decode(string)
        guard decoded.count > 4 else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }

        let payload = decoded.prefix(decoded.count - 4)
        let checksum = decoded.suffix(4)
        let expected = Data(SHA256.hash(data: Data(SHA256.hash(data: payload)))).prefix(4)
        guard checksum.elementsEqual(expected) else {
            throw WatchOnlyAccountError.invalidExtendedPublicKey
        }

        return Data(payload)
    }

    private static func base58Decode(_ string: String) throws -> Data {
        var bytes: [UInt8] = [0]
        for character in string.utf8 {
            guard let digit = base58Alphabet.firstIndex(of: character) else {
                throw WatchOnlyAccountError.invalidExtendedPublicKey
            }

            var carry = digit
            for index in bytes.indices.reversed() {
                carry += 58 * Int(bytes[index])
                bytes[index] = UInt8(carry & 0xFF)
                carry >>= 8
            }
            while carry > 0 {
                bytes.insert(UInt8(carry & 0xFF), at: 0)
                carry >>= 8
            }
        }

        // Each leading '1' encodes a leading zero byte that the arithmetic above cannot represent.
        let leadingZeros = string.utf8.prefix { $0 == base58Alphabet[0] }.count
        let significant = bytes.drop { $0 == 0 }
        return Data(repeating: 0, count: leadingZeros) + Data(significant)
    }

    private static func isValidCompressedPublicKey(_ key: Data) -> Bool {
        (try? P256K.KeyAgreement.PublicKey(dataRepresentation: key, format: .compressed)) != nil
    }
}
