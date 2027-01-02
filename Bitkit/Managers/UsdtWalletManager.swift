import BitkitCore
import Combine
import CryptoKit
import Foundation
import Observation

enum UsdtWalletError: Error {
    case selfSend
    case cannotDisable
    case balanceOutdated
}

@Observable @MainActor
final class UsdtWalletManager {
    private nonisolated(unsafe) static let backupStateChanged = PassthroughSubject<Void, Never>()
    nonisolated static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        backupStateChanged.eraseToAnyPublisher()
    }

    let receivedTxPublisher = PassthroughSubject<UsdtTransfer, Never>()
    private(set) var balance: UInt64? {
        didSet {
            balanceIsStale = balance == nil
            if let balance {
                displayBalanceCache.save(balance, address: address)
            }
        }
    }

    private(set) var balanceIsStale = true
    private(set) var cachedBalance: UInt64?
    private let displayBalanceCache: UsdtDisplayBalanceCache
    private(set) var address = ""
    private(set) var receiveUri = ""
    private(set) var transfers: [UsdtTransfer] = [] {
        didSet {
            // One whose block was replaced is pending again, and can be confirmed anew.
            balanceReadFor.subtract(Self.pendingSends(transfers))
            if oldValue != transfers {
                Self.backupStateChanged.send()
            }
        }
    }

    private var pendingDepositIds: Set<String> = []
    private(set) var historyComplete = false
    /// Before the first complete history sync, a confirmed receipt counts as new only if its block time is after this
    /// point (first refresh after launch or wipe, or the start of a restore). Older entries are history the sync is still
    /// discovering.
    private var receiptsSince: UInt64?
    /// Starts with the receipts saved before launch or restored from a backup, which were already celebrated.
    private var announcedReceiptIds: Set<String> = []
    private var receiptEpoch = 0
    /// Open from the start of a restore until it ends, so later restore steps keep the window's start time.
    private var restoreReceiptWindowOpen = false
    private(set) var refreshing = false
    private(set) var recoveryGeneration = 0
    var errorMessage: String?
    /// The send views on screen. One that starts anew and the one it replaces appear and go in any order.
    var shownSends: Set<UUID> = []
    var isSendPresented: Bool {
        !shownSends.isEmpty
    }

    private var core: UsdtWallet?
    /// Core gives a quote once, so those given since the app started are kept for a payment made on one later.
    private var quotes: [String: UsdtQuote] = [:]
    private var receiveAddressCache: (fingerprint: SHA256.Digest, address: String)?
    private let storageDirectory: URL
    private let rpcUrl: String?
    private let bundlerUrl: String?
    private let loadCredentials: @MainActor () async throws -> (String, String?)
    private let depositClient: @Sendable (_ address: String, _ serviceUrl: String) throws -> UsdtDepositClient
    private var wiping = false
    private var recoveryPaused = false
    private var activeOperations = 0
    private var initialization: Task<UsdtWallet, Error>?
    private var wipeTask: Task<Void, Error>?
    private var nextHistoryRefresh = Date.distantPast
    private var historyRefreshRequested = false
    /// The confirmed payments the balance was read for, so none has it read again.
    private var balanceReadFor: Set<String> = []
    /// Counts the balance reads asked for, so one that ends after a later one did shows nothing.
    private var balanceReads = 0
    /// Which of them `balance` was last set by.
    private var balanceRead = 0
    private var nextRefresh = Date.distantPast
    /// When a payment was last sent here, by this phone's clock. A block can be dated by another one.
    private var lastSentAt = Date.distantPast
    private let now: () -> Date
    private var rateLimitedUntil = Date.distantPast
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    var isConfigured: Bool {
        Env.isUsdtEnabled && rpcUrl != nil && bundlerUrl != nil
    }

    var hasStoredWallet: Bool {
        get throws {
            guard FileManager.default.fileExists(atPath: storageDirectory.path) else { return false }
            return try FileManager.default.contentsOfDirectory(at: storageDirectory, includingPropertiesForKeys: nil)
                .contains { $0.lastPathComponent.hasPrefix("usdt-") && $0.pathExtension == "sqlite" }
        }
    }

    func shouldRefresh(enabled: Bool) -> Bool {
        enabled || hasProtectedFunds || (balanceIsStale && (try? hasStoredWallet) == true)
    }

    var hasProtectedFunds: Bool {
        UsdtPreference.protectsFunds(balance: balance, transfers: transfers) || !pendingDepositIds.isEmpty
    }

    var hasFundsOrPendingTransfers: Bool {
        UsdtPreference.hasFundsOrPendingTransfers(balance: balance, transfers: transfers) || !pendingDepositIds.isEmpty
    }

    func checkCanDisable() async throws {
        try beginOperation()
        defer { finishOperation() }
        guard !isSendPresented else { throw UsdtWalletError.cannotDisable }
        let wallet = try await wallet()
        transfers = try await BackgroundTime.during("usdt refreshTransfers") { try await wallet.refreshTransfers() }
        // Read after them, so it counts the payments they show as confirmed.
        try await updateBalance(from: wallet)
        try requireEmpty(!UsdtPreference.protectsFunds(balance: balance, transfers: transfers))
        if depositsConfigured {
            var offset: UInt32 = 0
            repeat {
                let page = try await depositHistory(offset: offset)
                for deposit in page.deposits where UsdtPreference.hasPendingDeposit(deposit.status) {
                    let detail = try await depositDetail(id: deposit.id, offset: offset)
                    guard !UsdtPreference.hasPendingDeposit(detail.order?.status ?? detail.deposit.status) else {
                        throw UsdtWalletError.cannotDisable
                    }
                }
                guard let next = page.nextOffset, next > offset else { break }
                offset = next
            } while true
            // One can have ended since the read above and brought its money.
            try await updateBalance(from: wallet)
        }
        try requireEmpty(!hasProtectedFunds)
    }

    private func requireEmpty(_ isEmpty: Bool) throws {
        guard isEmpty else { throw UsdtWalletError.cannotDisable }
        // Money can have just come in, which only the read asked for it shows.
        guard balanceRead == balanceReads else { throw UsdtWalletError.balanceOutdated }
    }

    func recordDepositStatus(id: String, status: String) {
        guard !wiping else { return }
        if UsdtPreference.hasPendingDeposit(status) {
            pendingDepositIds.insert(id)
        } else {
            pendingDepositIds.remove(id)
        }
    }

    var networkName: String {
        "Arbitrum One"
    }

    init(
        storageDirectory: URL = Env.bitkitCoreStorage(walletIndex: 0),
        rpcUrl: String? = Env.usdtRpcUrl,
        bundlerUrl: String? = Env.usdtBundlerUrl,
        now: @escaping () -> Date = Date.init,
        core: UsdtWallet? = nil,
        defaults: UserDefaults = .standard,
        loadCredentials: @escaping @MainActor () async throws -> (String, String?) = {
            try await ServiceQueue.background(.core, wrapErrors: false) {
                guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: 0)) else { throw UsdtError.InvalidCredentials }
                return try (mnemonic, Keychain.loadString(key: .bip39Passphrase(index: 0)))
            }
        },
        depositClient: @escaping @Sendable (_ address: String, _ serviceUrl: String) throws -> UsdtDepositClient = {
            try UsdtDepositClient(address: $0, serviceUrl: $1)
        }
    ) {
        self.now = now
        self.core = core
        displayBalanceCache = UsdtDisplayBalanceCache(storageDirectory: storageDirectory, rpcUrl: rpcUrl,
                                                      bundlerUrl: bundlerUrl, defaults: defaults)
        self.storageDirectory = storageDirectory
        self.rpcUrl = rpcUrl
        self.bundlerUrl = bundlerUrl
        self.loadCredentials = loadCredentials
        self.depositClient = depositClient
    }

    func loadCachedBalance() async {
        guard !wiping else { return }
        do {
            let address = try await receiveAddress()
            try Task.checkCancellation()
            guard !wiping else { return }
            cachedBalance = displayBalanceCache.balance(for: address)
        } catch is CancellationError {
        } catch {
            cachedBalance = nil
        }
    }

    /// A refresh that runs now, for a screen that needs the current balance: it waits for one already running, then
    /// refreshes before the usual interval. A rate limit still holds it off.
    func refreshNow() async {
        await waitForRefresh()
        guard !Task.isCancelled else { return }
        nextRefresh = now()
        await refresh()
    }

    private func waitForRefresh(until deadline: ContinuousClock.Instant? = nil) async {
        while refreshing, !Task.isCancelled, deadline.map({ ContinuousClock.now < $0 }) ?? true {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func refresh(includeHistory: Bool = false) async {
        guard isConfigured, !wiping else { return }
        historyRefreshRequested = historyRefreshRequested || includeHistory
        guard !refreshing, now() >= rateLimitedUntil else { return }
        let historyDue = historyRefreshRequested && !isSendPresented && now() >= nextHistoryRefresh
        guard historyDue || now() >= nextRefresh else { return }
        var refreshDelay: TimeInterval = 10
        activeOperations += 1
        refreshing = true
        balanceIsStale = true
        defer { refreshing = false; nextRefresh = max(rateLimitedUntil, now().addingTimeInterval(refreshDelay)); finishOperation() }
        do {
            let wallet = try await wallet()
            let previousTransfers = historyComplete ? transfers : nil
            let epoch = receiptEpoch
            var sending = Self.pendingSends(transfers)
            defer {
                if !sending.isSubset(of: Self.pendingSends(transfers)) {
                    PaykitAttemptLookups.shared.attemptMayHaveChanged()
                }
            }
            let saved = try await ServiceQueue.background(.core, wrapErrors: false) { try wallet.history() }
            transfers = saved
            // Also those of before the app started.
            sending.formUnion(Self.pendingSends(transfers))
            if receiptsSince == nil {
                receiptsSince = Self.receiptBaseline(now())
                announcedReceiptIds.formUnion(Self.receiptIds(transfers))
            }
            // A sync that was cut short can have stored some, and the next one may have to wait.
            announceReceipts(after: epoch == receiptEpoch ? previousTransfers : nil)
            var settlementError: Error?
            do {
                try await updateBalance(from: wallet)
                // The balance above can be from before some were confirmed, also of those sent since.
                try await refreshTransfers(of: wallet, confirmed: Self.confirmedSends(saved).subtracting(sending))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let error = error as? UsdtError, case .RateLimited = error {
                    throw error
                }
                settlementError = error
            }
            try Task.checkCancellation()
            // With those from before the refresh, as the block that has just confirmed one can be dated after the phone's time.
            if historyRefreshRequested, !isSendPresented, !hasJustSent(saved + transfers), now() >= nextHistoryRefresh {
                historyRefreshRequested = false
                nextHistoryRefresh = now().addingTimeInterval(10)
                let complete = try await BackgroundTime.during("usdt syncHistory") { try await wallet.syncHistory() }
                historyComplete = historyComplete || complete
                // Not the older ones that the history only now brings.
                let pending = Self.pendingSends(transfers)
                transfers = try await ServiceQueue.background(.core, wrapErrors: false) { try wallet.history() }
                let received = announceReceipts(after: epoch == receiptEpoch ? previousTransfers : nil).map(\.id)
                readBalance(after: Self.confirmedSends(transfers).intersection(pending).union(received))
            }
            if let settlementError {
                throw settlementError
            }
            errorMessage = nil
        } catch is CancellationError {
        } catch {
            if let error = error as? UsdtError, case .RateLimited = error {
                refreshDelay = 60; rateLimitedUntil = now().addingTimeInterval(60)
            }
            errorMessage = Self.message(for: error)
            Logger.warn("Failed to refresh USDT: \(Self.message(for: error))", context: "UsdtWalletManager")
        }
    }

    /// Whether a payment was made in the last minute, also one in `transfers` from before the app started. A sync keeps core busy
    /// for up to 20 seconds, and until it ends the payment can't be looked up and gets no proof, also once it is confirmed.
    private func hasJustSent(_ transfers: [UsdtTransfer]) -> Bool {
        let sentAt = [lastSentAt.timeIntervalSince1970] + transfers.filter { !$0.isIncoming }.map { Double($0.timestamp) }
        return sentAt.contains { (0 ..< 60).contains(now().timeIntervalSince1970 - $0) }
    }

    private static func pendingSends(_ transfers: [UsdtTransfer]) -> Set<String> {
        Set(transfers.filter { !$0.isIncoming && $0.status == .pending }.map(\.id))
    }

    private static func confirmedSends(_ transfers: [UsdtTransfer]) -> Set<String> {
        Set(transfers.filter { !$0.isIncoming && $0.status == .confirmed }.map(\.id))
    }

    /// Asks how the pending payments ended, and has the balance read when more than those of `confirmed` are confirmed now.
    private func refreshTransfers(of wallet: UsdtWallet, confirmed: Set<String>) async throws {
        transfers = try await BackgroundTime.during("usdt refreshTransfers") { try await wallet.refreshTransfers() }
        readBalance(after: Self.confirmedSends(transfers).subtracting(confirmed))
    }

    @discardableResult
    private func announceReceipts(after previous: [UsdtTransfer]?) -> [UsdtTransfer] {
        let received = Self.newIncomingTransfers(
            previous: previous, current: transfers, since: receiptsSince ?? 0, announced: announcedReceiptIds
        )
        announcedReceiptIds.formUnion(received.map(\.id))
        for transfer in received {
            receivedTxPublisher.send(transfer)
        }
        return received
    }

    /// Without `previous` (history not yet complete), only receipts with a block time at or after `since` are new.
    static func newIncomingTransfers(
        previous: [UsdtTransfer]?,
        current: [UsdtTransfer],
        since: UInt64,
        announced: Set<String>
    ) -> [UsdtTransfer] {
        let knownIds = receiptIds(previous ?? []).union(announced)
        return current.filter {
            $0.isIncoming && $0.status == .confirmed && $0.amount > 0 && !knownIds.contains($0.id) &&
                (previous != nil || $0.timestamp >= since)
        }
    }

    private static func receiptIds(_ transfers: [UsdtTransfer]) -> Set<String> {
        Set(transfers.filter { $0.isIncoming && $0.status == .confirmed }.map(\.id))
    }

    /// Allows for block timestamps that trail the device clock.
    private static func receiptBaseline(_ date: Date) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970 - 60))
    }

    /// Starts the receipt window when a restore begins, before backup discovery, so a receipt that confirms while
    /// backups are found and downloaded still celebrates. Keeps the announced IDs, so a receipt celebrated just
    /// before a restore is not celebrated again.
    func startRestoreReceiptWindow() {
        receiptEpoch &+= 1
        guard !restoreReceiptWindowOpen else { return }
        restoreReceiptWindowOpen = true
        receiptsSince = Self.receiptBaseline(now())
    }

    func endRestoreReceiptWindow() {
        restoreReceiptWindowOpen = false
    }

    /// The quote given under `id` since the app started, nil for an unknown one.
    func quoted(_ id: String) -> UsdtQuote? {
        quotes[id]
    }

    private func keep(_ quote: UsdtQuote) -> UsdtQuote {
        let seconds = UInt64(max(0, now().timeIntervalSince1970))
        quotes = quotes.filter { $0.value.expiresAt > seconds }
        quotes[quote.id] = quote
        return quote
    }

    func quote(recipient: String, amount: String, destination: UsdtDestination) async throws -> UsdtQuote {
        try beginOperation()
        defer { finishOperation() }
        return try await keep(withRateLimit {
            let value = try usdtParseAmount(value: amount.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: "."))
            let wallet = try await wallet()
            if recipient.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(wallet.receiveAddress()) == .orderedSame {
                throw UsdtWalletError.selfSend
            }
            return try await BackgroundTime.during("usdt quoteTransfer") {
                try await wallet.quoteTransfer(recipient: recipient, amount: value, destination: destination)
            }
        })
    }

    func quoteMaximum(recipient: String, destination: UsdtDestination) async throws -> UsdtQuote {
        try beginOperation()
        defer { finishOperation() }
        return try await keep(withRateLimit {
            let wallet = try await wallet()
            if recipient.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(wallet.receiveAddress()) == .orderedSame {
                throw UsdtWalletError.selfSend
            }
            return try await BackgroundTime.during("usdt quoteMaxTransfer") {
                try await wallet.quoteMaxTransfer(recipient: recipient, destination: destination)
            }
        })
    }

    func backupSnapshot() async throws -> String? {
        guard try hasStoredWallet else { return nil }
        try beginOperation(requiresNetwork: false)
        defer { finishOperation() }
        let wallet = try await wallet(requiresNetwork: false)
        return try await ServiceQueue.background(.core, wrapErrors: false) { try wallet.exportBackup() }
    }

    func restoreBackup(_ snapshot: String) async throws {
        try beginOperation(requiresNetwork: false)
        defer { finishOperation() }
        let wallet = try await wallet(requiresNetwork: false)
        try await BackgroundTime.during("usdt restoreBackup") { try await wallet.restoreBackup(snapshot: snapshot) }
        displayBalanceCache.clear()
        cachedBalance = nil
        balance = nil
        pendingDepositIds.removeAll()
        transfers = try BackgroundTime.during("usdt history") { try wallet.history() }
        historyComplete = false
        if receiptsSince == nil {
            receiptsSince = Self.receiptBaseline(now())
        }
        receiptEpoch &+= 1
        announcedReceiptIds.formUnion(Self.receiptIds(transfers))
    }

    func receiveAddress() async throws -> String {
        try beginOperation()
        defer { finishOperation() }
        let credentials = try await loadCredentials()
        try Task.checkCancellation()
        let fingerprint = SHA256.hash(data: Data("\(credentials.0.utf8.count):\(credentials.0)\(credentials.1 ?? "")".utf8))
        if let cached = receiveAddressCache, cached.fingerprint == fingerprint {
            return cached.address
        }
        receiveAddressCache = nil
        let address = try await ServiceQueue.background(.core, wrapErrors: false) {
            try usdtAddress(mnemonic: credentials.0, passphrase: credentials.1)
        }
        try Task.checkCancellation()
        receiveAddressCache = (fingerprint, address)
        return address
    }

    /// Pays `quote` once for the sheet opening `sendID` (see `UsdtSendAttempts`): another send for it is refused as
    /// pending, unless the first one surely left no transfer.
    ///
    /// `recheckBeforeSubmission` runs after the last await before the core queue, where the caller's task and its
    /// cancellation are still visible; `beforeSubmission` runs on the queue, right before the submission. Core never
    /// submits the transfer after `submissionDeadline`, also not when it tries a stored one again.
    func send(_ quote: UsdtQuote,
              sendID: UUID? = nil,
              submissionDeadline: Date? = nil,
              recheckBeforeSubmission: @MainActor () async throws -> Void = {},
              beforeSubmission: @escaping @MainActor () async throws -> Void = {}) async throws
    {
        try beginOperation()
        defer { finishOperation() }
        guard UsdtSendAttempts.shared.start(sendID) else { throw UsdtError.PendingTransfer }
        var mayHaveSent = false
        defer {
            if !mayHaveSent {
                UsdtSendAttempts.shared.release(sendID)
            }
        }
        return try await withRateLimit {
            let wallet = try await wallet()
            let credentials = try await loadCredentials()
            try await recheckBeforeSubmission()
            mayHaveSent = true
            lastSentAt = now()
            do {
                let transfer = try await ServiceQueue.background(.core, wrapErrors: false) {
                    try await beforeSubmission()
                    return try await wallet.sendWithDeadline(
                        quoteId: quote.id, mnemonic: credentials.0, passphrase: credentials.1,
                        submissionDeadline: submissionDeadline?.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                    )
                }
                transfers.removeAll { $0.id == transfer.id }
                transfers.insert(transfer, at: 0)
            } catch {
                if let saved = try? await ServiceQueue.background(.core, wrapErrors: false, { try wallet.history() }) {
                    transfers = saved
                    // Core stores a transfer before it submits it.
                    mayHaveSent = saved.contains { $0.id == quote.id }
                }
                throw error
            }
        }
    }

    func paymentProof(quoteId: String, binding: UsdtPaymentProofBinding) async throws -> UsdtPaymentProof? {
        try beginOperation()
        defer { finishOperation() }
        return try await withRateLimit {
            let core = try await wallet()
            let credentials = try await loadCredentials()
            return try await BackgroundTime.during("usdt createPaymentProof") {
                try await core.createPaymentProof(transferId: quoteId, binding: binding, mnemonic: credentials.0, passphrase: credentials.1)
            }
        }
    }

    func storedTransfer(_ id: String) async throws -> UsdtTransfer? {
        try beginOperation()
        defer { finishOperation() }
        let core = try await wallet()
        return try await ServiceQueue.background(.core, wrapErrors: false) { try core.history().first { $0.id == id } }
    }

    func retryTransfer(_ id: String) async throws {
        try beginOperation()
        defer { finishOperation() }
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        try await withRateLimit {
            let wallet = try await wallet()
            let history = try BackgroundTime.during("usdt history") { try wallet.history() }
            guard let transfer = history.first(where: { $0.id == id }) else { throw UsdtError.InvalidBackup }
            guard transfer.status == .pending else { return }
            try await refreshTransfers(of: wallet, confirmed: Self.confirmedSends(history))
        }
    }

    func verifyPayment(binding: UsdtPaymentProofBinding, proof: UsdtPaymentProof) async throws -> UsdtVerifiedPayment? {
        try beginOperation()
        defer { finishOperation() }
        let verified = try await wallet().verifyPaymentProof(binding: binding, proof: proof)
        if let verified {
            readBalance(after: [verified.transferId])
        }
        return verified
    }

    /// Asks for the transfer until it isn't pending anymore, for as long as `limit` says, and after a refresh that is running,
    /// which can have asked before the payment was confirmed. A refresh that outlasts `limit` asks itself. `.zero` asks once and
    /// waits for the whole refresh, as its caller has a limit of its own.
    func waitForTransfer(_ id: String, upTo limit: Duration = .seconds(5)) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        await waitForRefresh(until: limit > .zero ? deadline : nil)
        guard isConfigured, !wiping, !refreshing, !Task.isCancelled, now() >= rateLimitedUntil else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            try beginOperation()
            defer { finishOperation() }
            let wallet = try await wallet()
            repeat {
                try Task.checkCancellation()
                let transfer = try await Task
                    .detached { try await BackgroundTime.during("usdt checkRecentExecution") { try await wallet.checkRecentExecution(id: id) } }.value
                try Task.checkCancellation()
                guard let transfer else { return }
                transfers.removeAll { $0.id == transfer.id }
                transfers.insert(transfer, at: 0)
                errorMessage = nil
                if transfer.status == .confirmed {
                    readBalance(after: [transfer.id])
                }
                guard transfer.status == .pending, clock.now < deadline else { return }
                try await Task.sleep(for: .seconds(1))
            } while clock.now < deadline
        } catch is CancellationError {
        } catch {
            if let error = error as? UsdtError, case .RateLimited = error {
                rateLimitedUntil = now().addingTimeInterval(60)
                nextRefresh = max(nextRefresh, rateLimitedUntil)
            }
            guard !Task.isCancelled else { return }
            errorMessage = Self.message(for: error)
            Logger.warn("Failed to check USDT payment: \(Self.message(for: error))", context: "UsdtWalletManager")
        }
    }

    /// Reads the balance once after the payments `ids`, sent or received, were confirmed, unless it was read for each of them.
    /// Nothing waits for it.
    private func readBalance(after ids: Set<String>) {
        let ids = ids.subtracting(balanceReadFor)
        guard !ids.isEmpty else { return }
        // What shows is from before the payments until this read or a later one ends.
        balanceIsStale = true
        do { try beginOperation() } catch { return }
        balanceReadFor.formUnion(ids)
        balanceReads += 1
        let read = balanceReads
        Task {
            defer { finishOperation() }
            do {
                let wallet = try await wallet()
                try await withRateLimit { try await updateBalance(from: wallet, read: read) }
            } catch {
                balanceReadFor.subtract(ids)
                nextRefresh = max(nextRefresh, rateLimitedUntil)
                let message = Self.message(for: error)
                Logger.warn("Failed to read the USDT balance after '\(ids.sorted())': \(message)", context: "UsdtWalletManager")
            }
        }
    }

    private func updateBalance(from wallet: UsdtWallet) async throws {
        balanceReads += 1
        try await updateBalance(from: wallet, read: balanceReads)
    }

    private func updateBalance(from wallet: UsdtWallet, read: Int) async throws {
        let current = try await wallet.balance()
        // A later one can still be under way, or have failed.
        if read > balanceRead {
            balance = current
            balanceRead = read
            // And it can know of a payment this one doesn't.
            balanceIsStale = read != balanceReads
        }
    }

    var depositsConfigured: Bool {
        isConfigured && Env.usdtDepositsUrl != nil
    }

    func sendDestinations() async throws -> [UsdtDestination] {
        try beginOperation()
        defer { finishOperation() }
        let extra = try await wallet().orchestraDestinations()
        return Env.usdtDestinations + extra.filter { !Env.usdtDestinations.contains($0) }
    }

    func depositNetworks() async throws -> [UsdtDepositNetwork] {
        guard depositsConfigured else { return [] }
        return try await withDeposits { client, _, _ in try await client.networks() }
    }

    func prepareDeposit(network: UsdtDepositNetwork, amount: String) async throws -> UsdtDepositAddress {
        let value = try usdtParseAmount(value: amount.replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: "."))
        return try await withDeposits { client, mnemonic, passphrase in
            try await client.receive(network: network, amount: value, mnemonic: mnemonic, passphrase: passphrase)
        }
    }

    func depositHistory(offset: UInt32) async throws -> UsdtDepositPage {
        let page = try await withDeposits { client, mnemonic, passphrase in
            try await client.history(offset: offset, mnemonic: mnemonic, passphrase: passphrase)
        }
        for deposit in page.deposits {
            recordDepositStatus(id: deposit.id, status: deposit.status)
        }
        return page
    }

    func depositDetail(id: String, offset: UInt32) async throws -> UsdtDepositDetail {
        let detail = try await withDeposits { client, mnemonic, passphrase in
            try await client.detail(depositId: id, offset: offset, mnemonic: mnemonic, passphrase: passphrase)
        }
        recordDepositStatus(id: id, status: detail.order?.status ?? detail.deposit.status)
        return detail
    }

    func refundDeposit(_ deposit: UsdtDeposit, offset: UInt32, address: String) async throws {
        guard let network = UsdtDepositNetwork.named(deposit.network) else { throw UsdtError.DepositNeedsAttention }
        try await withDeposits { client, mnemonic, passphrase in
            try await client.requestRefund(depositId: deposit.id, offset: offset, refundAddress: address,
                                           network: network, mnemonic: mnemonic, passphrase: passphrase)
        }
    }

    private func withDeposits<T>(_ operation: @escaping @Sendable (UsdtDepositClient, String, String?) async throws -> T) async throws -> T {
        try beginOperation()
        defer { finishOperation() }
        guard depositsConfigured, let url = Env.usdtDepositsUrl else { throw UsdtError.NotConfigured }
        let credentials = try await loadCredentials()
        return try await ServiceQueue.background(.core, wrapErrors: false) { [depositClient] in
            let owner = try usdtAddress(mnemonic: credentials.0, passphrase: credentials.1)
            let client = try depositClient(owner, url)
            return try await operation(client, credentials.0, credentials.1)
        }
    }

    func wipe() async throws {
        if let wipeTask {
            return try await wipeTask.value
        }
        wiping = true
        let task = Task { try await performWipe() }
        wipeTask = task
        defer { wipeTask = nil }
        try await task.value
    }

    var canRecoverTransfers: Bool {
        !recoveryPaused && !UsdtRecoveryRestoreGate.isPending
    }

    func pauseForRecoveryRestore() async {
        recoveryPaused = true
        startRestoreReceiptWindow()
        if activeOperations > 0 {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
    }

    func resumeAfterRecoveryRestore() {
        recoveryPaused = false
        restoreReceiptWindowOpen = false
    }

    private func performWipe() async throws {
        if activeOperations > 0 {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
        core = nil
        quotes = [:]
        recoveryPaused = false
        receiveAddressCache = nil
        displayBalanceCache.clear()
        cachedBalance = nil
        balance = nil
        balanceReadFor.removeAll()
        (balanceReads, balanceRead) = (0, 0)
        address = ""
        receiveUri = ""
        transfers = []
        pendingDepositIds.removeAll()
        historyComplete = false
        receiptsSince = nil
        restoreReceiptWindowOpen = false
        announcedReceiptIds.removeAll()
        receiptEpoch &+= 1
        errorMessage = nil
        let directory = storageDirectory
        try await ServiceQueue.background(.core, wrapErrors: false) {
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where file.lastPathComponent.hasPrefix("usdt-") &&
                ["sqlite", "sqlite-wal", "sqlite-shm"].contains(file.pathExtension)
            {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    private func withRateLimit<T>(_ operation: () async throws -> T) async throws -> T {
        guard now() >= rateLimitedUntil else { throw UsdtError.RateLimited }
        do { return try await operation() }
        catch {
            if let error = error as? UsdtError, case .RateLimited = error {
                rateLimitedUntil = now().addingTimeInterval(60)
            }
            throw error
        }
    }

    private func beginOperation(requiresNetwork: Bool = true) throws {
        guard !wiping else { throw CancellationError() }
        guard !requiresNetwork || canRecoverTransfers else { throw UsdtError.BackupUnavailable }
        activeOperations += 1
    }

    private func finishOperation() {
        activeOperations -= 1
        if activeOperations == 0 {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    /// Whether a USDT send to `recipient` is still pending in the wallet's stored history, read now so a relaunch
    /// before the history loads still finds it: a payment from Spending to that recipient waits, as both could deliver.
    func hasPendingSend(to recipient: String) async throws -> Bool {
        try beginOperation(requiresNetwork: false)
        defer { finishOperation() }
        let wallet = try await wallet(requiresNetwork: false)
        let history = try await ServiceQueue.background(.core, wrapErrors: false) { try wallet.history() }
        return Self.hasPendingSend(to: recipient, in: history)
    }

    nonisolated static func hasPendingSend(to recipient: String, in transfers: [UsdtTransfer]) -> Bool {
        // A bridging send, or one needing attention, can still deliver.
        transfers.contains {
            !$0.isIncoming && [.pending, .bridging, .bridgeNeedsAttention].contains($0.status)
                && $0.recipient.caseInsensitiveCompare(recipient) == .orderedSame
        }
    }

    private func wallet(requiresNetwork: Bool = true) async throws -> UsdtWallet {
        guard !requiresNetwork || canRecoverTransfers else { throw UsdtError.BackupUnavailable }
        if requiresNetwork, !isConfigured {
            throw UsdtError.NotConfigured
        }
        if let core {
            return core
        }
        if let initialization {
            return try await initialization.value
        }
        // Core's constructor requires URLs even for local export/restore. Network operations remain configuration-gated.
        let task = Task {
            try await initializeWallet(bundlerUrl: bundlerUrl ?? "http://127.0.0.1:1", rpcUrl: rpcUrl ?? "http://127.0.0.1:1")
        }
        initialization = task
        defer { initialization = nil }
        return try await task.value
    }

    private func initializeWallet(bundlerUrl: String, rpcUrl: String) async throws -> UsdtWallet {
        let credentials = try await loadCredentials()
        let address = try await ServiceQueue.background(.core, wrapErrors: false) {
            try usdtAddress(mnemonic: credentials.0, passphrase: credentials.1)
        }
        let path = storageDirectory.appendingPathComponent("usdt-\(address).sqlite").path
        let backup = UsdtVssBackup { [weak self] in self?.recoveryGeneration &+= 1 }
        let wallet = try await ServiceQueue.background(.core, wrapErrors: false) {
            try UsdtWallet(
                address: address,
                storagePath: path,
                rpcUrl: rpcUrl,
                bundlerUrl: bundlerUrl,
                bridgeUrl: Env.usdtBridgesUrl,
                backup: backup
            )
        }
        self.address = wallet.receiveAddress()
        cachedBalance = displayBalanceCache.balance(for: self.address)
        receiveUri = wallet.receiveUri()
        core = wallet
        return wallet
    }

    static func message(for error: Error) -> String {
        if let error = error as? UsdtWalletError {
            return t(error == .selfSend ? "usdt__error_self_send" : "usdt__disable_unavailable")
        }
        guard let error = error as? UsdtError else { return t("usdt__error_network") }
        switch error {
        case .NotConfigured: return t("usdt__error_configuration")
        case .InvalidAmount: return t("usdt__error_amount")
        case .BridgeAmountTooSmall: return t("usdt__error_bridge_amount")
        case let .BridgeAmountBelowMinimum(minUsdCents):
            return minUsdCents.map { t("usdt__deposit_minimum", variables: ["amount": $0.usdCents]) }
                ?? t("usdt__error_bridge_minimum")
        case let .BridgeAmountAboveMaximum(maxUsdCents):
            return maxUsdCents.map { t("usdt__deposit_maximum", variables: ["amount": $0.usdCents]) }
                ?? t("usdt__error_bridge_maximum")
        case .BridgeLiquidityUnavailable: return t("usdt__error_bridge_liquidity")
        case .InvalidAddress, .WrongNetwork: return t("usdt__error_address")
        case .InsufficientBalance: return t("usdt__error_balance")
        case .QuoteExpired: return t("usdt__error_expired")
        case .SubmissionDeadlineExpired: return t("wallet__payment_request_expired")
        case .InvalidSubmissionDeadline: return t("wallet__payment_request_unavailable")
        case .PendingTransfer: return t("usdt__error_pending")
        case .DepositNeedsAttention: return t("usdt__deposit_attention")
        case .DepositNotFound: return t("usdt__deposit_not_found")
        case .DepositAuthorizationRejected: return t("usdt__deposit_authorization")
        case let .DepositAmountOutOfRange(minUsdCents, maxUsdCents):
            let message = t("usdt__deposit_amount_out_of_range")
            guard minUsdCents != nil || maxUsdCents != nil else { return message }
            return t("usdt__deposit_limits") + ": " +
                (minUsdCents?.usdCents ?? "—") + " – " + (maxUsdCents?.usdCents ?? "—")
        case .UnsupportedRoute: return t("usdt__error_route")
        case .InvalidCredentials: return t("usdt__error_wallet")
        case .ClockSkew: return t("usdt__error_clock")
        case .UnsupportedDelegation: return t("usdt__error_delegation")
        case .BackupUnavailable: return t("usdt__error_backup")
        case .InvalidBackup: return t("usdt__error_storage")
        case .Storage: return t("usdt__error_storage")
        case .RateLimited: return t("usdt__error_rate_limit")
        case .LogRangeTooLarge: return t("usdt__error_response")
        case .InvalidPaymentProof, .InvalidResponse: return t("usdt__error_response")
        case let .TransactionRejected(reason):
            return t(reason == "Paymaster fee collection failed" ? "usdt__error_fee_collection" : "usdt__error_rejected")
        case .NetworkUnavailable: return t("usdt__error_network")
        }
    }
}

extension UsdtDepositNetwork {
    static func named(_ value: String) -> Self? {
        switch value { case "solana": .solana
        case "polygon": .polygon
        case "bsc": .bsc
        case "base": .base
        case "tron": .tron; case "ethereum": .ethereum; default: nil }
    }
}

extension String {
    var usdCents: String {
        formattedUsdCents()
    }

    func formattedUsdCents(locale: Locale = .current) -> String {
        guard let value = UInt64(self) else { return "—" }
        return "$" + formatFiatAmount(Decimal(value) / 100, locale: locale)
    }
}

final class UsdtVssBackup: UsdtBackup, @unchecked Sendable {
    private let persistSnapshot: @Sendable (String) async throws -> Void
    private let onAcknowledged: @MainActor @Sendable () -> Void

    init(persistSnapshot: @escaping @Sendable (String) async throws -> Void = {
        try await BackupService.shared.persistUsdtRecoveryBackup(snapshot: $0)
    }, onAcknowledged: @escaping @MainActor @Sendable () -> Void) {
        self.persistSnapshot = persistSnapshot
        self.onAcknowledged = onAcknowledged
    }

    func persist(snapshot: String) async throws {
        do {
            try await persistSnapshot(snapshot)
            await onAcknowledged()
        } catch {
            Logger.error("unknown/\(String(reflecting: type(of: error)))", context: "USDT recovery backup failed")
            throw UsdtError.BackupUnavailable
        }
    }
}
