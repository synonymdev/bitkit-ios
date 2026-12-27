import Foundation

/// The on-chain wallet as the app sees it. Amounts are in satoshis and fee rates in sat/vB.
///
/// Errors are the wallet engine's own and reach the caller unchanged.
protocol OnchainBackend: Sendable {
    /// Read from the wallet's store, once every wallet sync requested before it has ended.
    func balance(account: OnchainAccount) async throws -> OnchainBalance

    /// A new receive address. `nil` uses the primary address type.
    func newAddress(account: OnchainAccount?) async throws -> OnchainAddress
    func addressAt(account: OnchainAccount, keychain: OnchainKeychain, index: UInt32) async throws -> OnchainAddress
    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32) async throws

    func monitoredAddressTypes() async throws -> [AddressType]
    func setPrimaryAddressType(_ type: AddressType) async throws
    func addMonitoredAddressType(_ type: AddressType) async throws
    func removeMonitoredAddressType(_ type: AddressType) async throws

    func spendableOutputs() async throws -> [OnchainUtxo]
    /// `from` limits the selection to these coins; `nil` selects from every spendable coin.
    func selectUtxos(
        targetSats: UInt64, satsPerVByte: UInt64, algorithm: OnchainCoinSelection, from: [OnchainOutpoint]?
    ) async throws -> [OnchainUtxo]
    func totalFee(address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> UInt64
    func sendAllFee(address: String, satsPerVByte: UInt64) async throws -> UInt64
    /// The rate, rounded up to a whole sat/vB, a child needs to bring its parent to the target.
    func cpfpFeeRate(parentTxid: String, urgent: Bool) async throws -> UInt64

    func sync() async throws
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
}

struct OnchainUtxo: Hashable, Sendable {
    let outpoint: OnchainOutpoint
    let valueSats: UInt64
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

/// Produced only by the backend before entering the native broadcast call.
struct PreparedOnchainSendNotSubmitted: Error {
    let underlying: Error
}

/// A signed transaction that is not broadcast until `broadcast` is called.
struct PreparedOnchainSend {
    let txid: String
    let inputs: [OnchainOutpoint]
    let recipientAmountSats: UInt64
    var miningFeeSats: UInt64?
    let broadcast: () async throws -> OnchainSendOutcome
}
