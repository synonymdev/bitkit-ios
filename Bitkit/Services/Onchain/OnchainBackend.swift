import Foundation

/// The on-chain wallet as the app sees it. Amounts are in satoshis and fee rates in sat/vB.
///
/// Errors are the wallet engine's own and reach the caller unchanged, so that each keeps its text. Code that acts
/// on why a transaction could not be built or sent reads the reason with `OnchainError.of`.
protocol OnchainBackend: OnchainSendWallet, OnchainAddressTypeWallet {
    /// Read from the wallet's store, once every wallet sync requested before it has ended.
    func balance(account: OnchainAccount) async throws -> OnchainBalance
    /// What `address` holds now, whether or not it is one of the wallet's. Asks the server.
    func addressBalanceSats(address: String) async throws -> UInt64

    /// A new receive address. `nil` uses the primary address type.
    func newAddress(account: OnchainAccount?) async throws -> OnchainAddress
    /// A new receive address of `account`. `isCurrent` is asked right before the address is revealed: when it says
    /// no, `CancellationError` is thrown and no address is used up.
    func newAddress(account: OnchainAccount, isCurrent: @escaping @Sendable () -> Bool) async throws -> OnchainAddress
    /// As `newAddress(account:isCurrent:)`, for an address a contact gets.
    func newContactAddress(account: OnchainAccount, isCurrent: @escaping @Sendable () -> Bool) async throws -> OnchainAddress
    func addressAt(account: OnchainAccount, keychain: OnchainKeychain, index: UInt32) async throws -> OnchainAddress
    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32) async throws
    /// `isCurrent` is asked right before the addresses are revealed, as in `newAddress`.
    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32, isCurrent: @escaping @Sendable () -> Bool) async throws

    func spendableOutputs() async throws -> [OnchainUtxo]
    /// `from` limits the selection to these coins; `nil` selects from every spendable coin.
    func selectUtxos(
        targetSats: UInt64, satsPerVByte: UInt64, algorithm: OnchainCoinSelection, from: [OnchainOutpoint]?
    ) async throws -> [OnchainUtxo]
    func totalFee(address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> UInt64
    /// What a send of everything, or of `utxos`, pays and delivers now. Its recipient amount is the maximum: coins that
    /// cost more in fee than they hold stay in the wallet, so the balance minus the fee is too high.
    func quoteSendAll(address: String, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> OnchainSendAllQuote
    /// The rate, rounded up to a whole sat/vB, a child needs to bring its parent to the target.
    /// `ownSatsPerVByte`, the app's own fast rate, is the target when the server has no estimate.
    func cpfpFeeRate(parentTxid: String, ownSatsPerVByte: UInt64?) async throws -> UInt64

    /// Replaces the wallet's own unconfirmed `txid` by one that pays `satsPerVByte`. `handOn` gets the ID of the new one
    /// right before the broadcast; when it throws, nothing is sent.
    func bumpFeeByRbf(
        txid: String, satsPerVByte: UInt64, handOn: @Sendable (_ txid: String) async throws -> OnchainHandedOn
    ) async throws -> OnchainSendOutcome
    /// Spends an output of the unconfirmed `txid` to `destination`, or to a new address of the wallet, at a rate
    /// that brings both to `satsPerVByte`.
    func accelerateByCpfp(txid: String, satsPerVByte: UInt64, destination: String?) async throws -> OnchainSendOutcome

    /// The wallet's own transactions that are in no block yet, with what the server last said of each.
    func pendingBroadcasts() async throws -> [OnchainBroadcastEntry]
    /// Hands the same signed transaction of a dropped payment to the server again. Only for a tap: nothing sends a
    /// payment again by itself.
    ///
    /// `PreparedOnchainSendNotSubmitted` means that it was not handed over now, and says nothing about the times before.
    func sendAgain(txid: String, deadline: PaykitPreciseInstant?) async throws -> OnchainSendOutcome

    func sync() async throws
}

/// The address types a wallet monitors: the on-chain wallet's, and ldk-node's, which follows it.
protocol OnchainAddressTypeWallet: Sendable {
    func monitoredAddressTypes() async throws -> [AddressType]
    func setPrimaryAddressType(_ type: AddressType) async throws
    func addMonitoredAddressType(_ type: AddressType) async throws
    func removeMonitoredAddressType(_ type: AddressType) async throws
}

/// The part of the wallet the send journal works with: it prepares the transactions of one payment and tells what
/// became of them.
protocol OnchainSendWallet {
    var currentWalletIndex: Int { get }
    /// The object that prepares and sends. A prepared transaction can only be sent while this is unchanged.
    var sendingWallet: AnyObject? { get }
    /// Runs `action` before the wallet stops, while it is still the one that prepares.
    func beforeWalletStops(_ action: @escaping () async -> Void)

    func prepareSend(
        address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?, deadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend
    func prepareSendAll(
        address: String, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?, deadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend
    /// The attempt's payment once more at `satsPerVByte`: the same address and amount, from coins that make it
    /// conflict with every earlier transaction of the attempt.
    func prepareRetry(_ attempt: OnchainSendAttempt, satsPerVByte: UInt64, deadline: PaykitPreciseInstant?) async throws -> PreparedOnchainSend
    /// Spends the attempt's coins back to the wallet at a fee above every transaction of the attempt.
    func prepareCancel(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend
    /// The same with those of the attempt's coins that can be spent now.
    func prepareCancelWithRemainingCoins(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend
    /// Whether the coins that are left can cancel the attempt while others are missing: for a payment of any kind, also
    /// while its request is open. Only with a complete view of a sync of this run that knows none of its transactions,
    /// when the address type of each missing coin is on, and when nothing else ends the attempt.
    func canCancelWithRemainingCoins(_ attempt: OnchainSendAttempt, syncsFirst: Bool) async throws -> Bool

    /// What the wallet knows now about the transactions of one payment.
    func broadcastStatus(txids: [String]) async throws -> OnchainBroadcastStatus
    /// Whether a fresh view of the chain shows that none of the attempt's transactions reached the network while the
    /// transactions its coins came from are known.
    func candidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt) async throws -> Bool
    /// A confirmed transaction that spends one of `coins` and is none of `candidates`. Nil when there is none, and
    /// when its inputs or outputs cannot be read. A coin that is merely not spendable is no evidence.
    func confirmedSpender(of coins: [OnchainOutpoint], notIn candidates: Set<String>) async throws -> OnchainSpender?
    /// Whether a coin that every transaction of the attempt spends can never come back, because the transaction that
    /// paid it lost its own coin to another one that is six blocks deep. Then none of the attempt's can confirm.
    func isCoinGone(_ attempt: OnchainSendAttempt) async throws -> Bool
}

extension OnchainBackend {
    /// The balances of several addresses, asked for at the same time. An address whose balance cannot be read is left
    /// out.
    func addressBalances(of addresses: [String]) async -> [String: UInt64] {
        var balances: [String: UInt64] = [:]

        await withTaskGroup(of: (String, UInt64?).self) { group in
            for address in addresses {
                group.addTask {
                    do {
                        let balance = try await self.addressBalanceSats(address: address)
                        return (address, balance)
                    } catch {
                        Logger.error("Failed to get the balance of an address: \(OnchainWalletService.redacted(error))", context: "OnchainBackend")
                        return (address, nil)
                    }
                }
            }

            for await (address, balance) in group {
                if let balance {
                    balances[address] = balance
                }
            }
        }

        return balances
    }
}

extension OnchainSendWallet {
    func beforeWalletStops(_: @escaping () async -> Void) {}
}

enum OnchainKeychain: Hashable, Sendable {
    case receive
    case change
}

struct OnchainAccount: Hashable, Sendable {
    let addressType: AddressType
    var accountIndex: UInt32 = 0
}

struct OnchainBalance: Equatable, Sendable {
    let totalSats: UInt64
    let spendableSats: UInt64
}

struct OnchainAddress: Equatable, Sendable {
    let address: String
    let index: UInt32
    let keychain: OnchainKeychain
}

/// A transaction output, which is what identifies a coin.
struct OnchainOutpoint: Codable, Hashable, Sendable {
    let txid: String
    let vout: UInt32

    /// To compare coins of different sources.
    var lowercased: OnchainOutpoint {
        OnchainOutpoint(txid: txid.lowercased(), vout: vout)
    }
}

struct OnchainUtxo: Hashable, Sendable {
    let outpoint: OnchainOutpoint
    let valueSats: UInt64
    var isConfirmed = false

    /// The same coin before and after its confirmation: a review keeps what was approved for it.
    static func == (one: OnchainUtxo, other: OnchainUtxo) -> Bool {
        one.outpoint == other.outpoint && one.valueSats == other.valueSats
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(outpoint)
    }
}

enum OnchainCoinSelection: Hashable, Sendable {
    case branchAndBound
    case largestFirst
    case oldestFirst
    case singleRandomDraw
}

/// What the network said about a broadcast transaction.
enum OnchainSendOutcome: Equatable, Sendable {
    case accepted(txid: String)
    case rejected(txid: String, reason: String)
    case unknown(txid: String)
}

/// One of the wallet's own transactions that is in no block yet. It names no address and no amount.
struct OnchainBroadcastEntry: Equatable, Sendable {
    enum State: Sendable {
        /// Handed over, and no server has listed it yet.
        case unknown
        case accepted
        /// The server no longer has it. Its coins can be spent again, and another node may still hold it.
        case dropped
    }

    enum Kind: Sendable {
        case send
        case sendAll
        case feeBump
        case cpfp
    }

    /// In lower case, as `replacesTxid`.
    let txid: String
    let state: State
    let kind: Kind
    let feeSats: UInt64
    var replacesTxid: String?
    /// Unix time in seconds.
    let createdAt: UInt64
}

/// What the server said of a transaction it was given again. The transaction counts as pending from then on.
enum OnchainRebroadcastOutcome: Equatable, Sendable {
    case accepted
    case unknown
    /// This server does not take it. Another node may have it, so it does not say that nothing was sent.
    case refused(reason: String)
}

/// What the wallet knows about the transactions of one payment.
enum OnchainBroadcastStatus: Equatable, Sendable {
    /// `txid` is the payment: the server has it, or it is confirmed. `feeSats` is nil when the wallet cannot tell.
    case accepted(txid: String, feeSats: UInt64?, isConfirmed: Bool = false)
    /// A transaction was handed over and the server has not listed it yet, or several are possible and none is
    /// confirmed.
    case unknown
    /// The server no longer has any of them. Another node may.
    case dropped
    /// The wallet has no record of one of them and lists none.
    case unlisted
}

/// A confirmed transaction that spent a coin of a payment.
struct OnchainSpender: Equatable, Sendable {
    struct Output: Equatable, Sendable {
        let address: String?
        let sats: UInt64
    }

    let txid: String
    let feeSats: UInt64?
    let outputs: [Output]

    /// What the transaction pays to `address`, nil when it has no output to it.
    func paidSats(to address: String) -> UInt64? {
        let wanted = Self.comparable(address)
        let paid = outputs.filter { $0.address.map(Self.comparable) == wanted }
        return paid.isEmpty ? nil : paid.reduce(0) { $0 + $1.sats }
    }

    /// A segwit address is the same address in upper and in lower case; every other kind is compared as written.
    static func comparable(_ address: String) -> String {
        let lowered = address.lowercased()
        return ["bc1", "tb1", "bcrt1"].contains(where: lowered.hasPrefix) ? lowered : address
    }
}

/// The confirmed transactions already read for the coins of one payment and found to spend none of them. A
/// transaction's inputs never change, so these are not read again while the search is for the same coins.
final class OnchainSpenderMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var coins: Set<OnchainOutpoint> = []
    private var unrelated: Set<String> = []

    func unrelated(to coins: Set<OnchainOutpoint>) -> Set<String> {
        lock.withLock { self.coins == coins ? unrelated : [] }
    }

    func add(_ txids: [String], unrelatedTo coins: Set<OnchainOutpoint>) {
        guard !txids.isEmpty else { return }
        lock.withLock {
            if self.coins != coins {
                self.coins = coins
                unrelated = []
            }
            unrelated.formUnion(txids.map { $0.lowercased() })
        }
    }

    func reset() {
        lock.withLock {
            coins = []
            unrelated = []
        }
    }

    /// The lowest block a confirmed spender of one of the coins can be in: a transaction cannot confirm below the
    /// transaction whose output it spends. Zero, which bounds nothing, when the height of a coin's transaction is not
    /// known.
    static func lowestSpenderHeight(of coins: Set<OnchainOutpoint>, heights: (_ txid: String) -> UInt32?) -> UInt32 {
        coins.map { heights($0.txid) ?? 0 }.min() ?? 0
    }
}

/// Nothing was sent: thrown by a backend's `broadcast` before the transaction was handed to a server, or after the
/// wallet took it back. Any other error of `broadcast` leaves the outcome unknown.
struct PreparedOnchainSendNotSubmitted: Error {
    let underlying: Error
}

/// A signed transaction that is not broadcast until `broadcast` is called.
struct PreparedOnchainSend {
    let txid: String
    let inputs: [OnchainOutpoint]
    let recipientAmountSats: UInt64
    var miningFeeSats: UInt64?
    /// What the newest transaction of the payment pays, when this retry pays another amount.
    var insteadOfSats: UInt64?
    /// Nothing tells what the newest transaction of the payment pays, so the user has to check the amount.
    var isAmountUnchecked = false
    /// Sends the transaction once: every later call gets the first call's result.
    let broadcast: () async throws -> OnchainSendOutcome
    /// Frees the coins of a transaction that will not be sent.
    var release: () async -> Void = {}
}

/// Runs a broadcast once and hands its result to every caller. The work is not cancelled with a caller.
final class OnchainBroadcastOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<OnchainSendOutcome, Error>?

    func run(_ broadcast: @escaping @Sendable () async throws -> OnchainSendOutcome) async throws -> OnchainSendOutcome {
        let task = lock.withLock {
            if let running = self.task {
                return running
            }
            let started = Task { try await broadcast() }
            self.task = started
            return started
        }
        return try await task.value
    }
}

/// The on-chain wallet the app uses. This is the one place that names it.
enum OnchainWallets {
    /// The wallet that addresses, coins, fees and sends come from.
    static var sending: any OnchainBackend {
        OnchainWalletService.shared
    }

    /// The wallet has looked once everywhere the seed can have been paid or spent. False while that is not known, as for
    /// a closed wallet: what it does not list may still turn up, so nothing is concluded from it.
    static var isComplete: Bool {
        get async { await isComplete(OnchainWalletService.shared) }
    }

    static func isComplete(_ wallet: any OnchainReadableWallet) async -> Bool {
        await (try? wallet.facts())?.completeOnce == true
    }

    /// Where the numbers come from that the app reads without a call to the wallet.
    static var reading: any OnchainReader {
        reading(node: .shared)
    }

    /// `node` is the caller's ldk-node service, which tests replace.
    static func reading(node: LightningService) -> any OnchainReader {
        CoreOnchainReader(lightning: node)
    }
}
