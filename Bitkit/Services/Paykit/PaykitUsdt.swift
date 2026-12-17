import BitkitCore
import Foundation
import Observation
import Paykit

/// USDT on Arbitrum as Paykit names it: the endpoint, the amount in atomic units (6 digits), and Bitkit's proof profile,
/// an EIP-712 signature by the sending account over a binding both sides rebuild from what their method calls carry.
enum PaykitUsdt {
    static let asset = "usdt"
    static let identifier = "usdt-arbitrum-address"
    static let fractionDigits: UInt32 = 6
    static let chainId = "42161"
    /// Binding fields no method call carries to both sides, so both sides use these constants.
    static let bindingPayer = "paykit"
    static let bindingAppId = "bitkit"
    static let bindingReference = "paykit"

    static var endpointSupport: EndpointSupport {
        EndpointSupport(identifier: identifier, fractionDigits: fractionDigits)
    }

    // MARK: Amounts

    static func amount(units: UInt64) -> Amount {
        Amount(asset: asset, value: PaykitBitcoin.decimalString(units: units, digits: Int(fractionDigits)))
    }

    /// The exact atomic units of a USDT `amount`; nil for another asset, a fraction of a unit or a malformed value.
    static func units(_ amount: Amount) -> UInt64? {
        guard amount.asset == asset else { return nil }
        return PaykitBitcoin.units(amount.value, digits: Int(fractionDigits))
    }

    // MARK: Endpoint

    /// The Arbitrum address an endpoint payload names, lowercased; nil for a malformed one. Accepts the bare address,
    /// and v0.1's `{"chain_id","token","value"}` object.
    static func address(payload: String) -> String? {
        var value = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
                  object["chain_id"] as? String == chainId, let address = object["value"] as? String
            else { return nil }
            value = address
        }
        guard value.count == 42, let address = try? usdtValidateRecipient(value: value, destination: .arbitrum) else { return nil }
        return address.lowercased()
    }

    // MARK: Proof

    /// What the payer signs and the payee checks. The attempt ID ties the proof to one Paykit payment, and the payee's
    /// address to one recipient.
    static func binding(payeeAddress: String, attemptId: String) -> UsdtPaymentProofBinding {
        UsdtPaymentProofBinding(
            payer: bindingPayer,
            payee: payeeAddress.lowercased(),
            paymentAppId: bindingAppId,
            paymentRequestId: attemptId,
            paymentReference: bindingReference,
            paymentEndpointIdentifier: identifier,
            periodStartsAt: "",
            periodEndsAt: "",
            conversionQuoteId: ""
        )
    }

    /// The proof a USDT payment carries in `paykit.payment_proof`, encoded with sorted keys.
    struct Proof: Codable, Equatable {
        static let type = "erc20-transfer-eip712"

        let type: String
        let chainId: String
        let transactionHash: String
        let receiptLogIndex: String
        let signature: String

        enum CodingKeys: String, CodingKey {
            case type, signature
            case chainId = "chain_id"
            case transactionHash = "transaction_hash"
            case receiptLogIndex = "receipt_log_index"
        }

        init(_ proof: UsdtPaymentProof) {
            type = Self.type
            chainId = proof.chainId
            transactionHash = proof.transactionHash.lowercased()
            receiptLogIndex = proof.receiptLogIndex
            signature = proof.signature
        }

        init?(json: Data) {
            guard let proof = try? JSONDecoder().decode(Proof.self, from: json), proof.type == Self.type,
                  proof.chainId == PaykitUsdt.chainId, proof.transactionHash.count == 66, proof.transactionHash.hasPrefix("0x"),
                  proof.transactionHash.dropFirst(2).allSatisfy(\.isHexDigit), proof.logIndex != nil, !proof.signature.isEmpty
            else { return nil }
            self = proof
        }

        var core: UsdtPaymentProof {
            UsdtPaymentProof(chainId: chainId, transactionHash: transactionHash, receiptLogIndex: receiptLogIndex, signature: signature)
        }

        var json: Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return (try? encoder.encode(self)) ?? Data()
        }

        private var logIndex: UInt64? {
            receiptLogIndex.allSatisfy { $0.isASCII && $0.isNumber } ? UInt64(receiptLogIndex) : nil
        }

        /// The transfer's log in its receipt, as core names a verified payment: UTF-8 of
        /// `42161:0x<lowercase hash>:<decimal log index>`. One log is one settlement, whoever's attempt reports it.
        var settlementId: Data? {
            logIndex.map { Data("\(chainId):\(transactionHash.lowercased()):\($0)".utf8) }
        }
    }
}

/// The USDT wallet as the Paykit payment method uses it.
protocol PaykitUsdtRail: Sendable {
    /// Whether USDT may be paid now: the build allows it and the user has it on, read at the moment of paying.
    func isTurnedOn() -> Bool
    /// The spendable balance in atomic units, read from a cache with no network; nil when unknown.
    func spendableUnits() -> UInt64?
    /// This wallet's Arbitrum address.
    func ownAddress() async throws -> String
    func quote(recipient: String, units: UInt64) async throws -> UsdtQuote
    /// Sends the quoted transfer, whose ID is the quote's. Throws `PaykitRailError.notSent` only when nothing went out.
    func send(_ quote: UsdtQuote) async throws
    /// The transfer stored under `id`, after checking its execution; nil when the wallet never stored it.
    func transfer(id: String) async throws -> UsdtTransfer?
    func proof(transferId: String, binding: UsdtPaymentProofBinding) async throws -> UsdtPaymentProof?
    func verify(binding: UsdtPaymentProofBinding, proof: UsdtPaymentProof) async throws -> UsdtVerifiedPayment?
}

enum PaykitUsdtRailError: Error {
    case unavailable
}

/// `PaykitUsdtRail` over the app's `UsdtWalletManager`.
final class PaykitUsdtLiveRail: PaykitUsdtRail, @unchecked Sendable {
    static let shared = PaykitUsdtLiveRail()

    private let manager: @MainActor () -> UsdtWalletManager?
    private let lock = NSLock()
    private var balance: UInt64?
    private var tracked: ObjectIdentifier?

    init(manager: @escaping @MainActor () -> UsdtWalletManager? = { BackupService.shared.usdtWallet }) {
        self.manager = manager
        Task { @MainActor [weak self] in
            guard let self, let wallet = manager() else { return }
            track(wallet)
        }
    }

    /// Mirrors `wallet`'s balance so selection can read it off the main thread.
    @MainActor
    func track(_ wallet: UsdtWalletManager) {
        let id = ObjectIdentifier(wallet)
        lock.withLock { tracked = id }
        observe(wallet, id: id)
    }

    @MainActor
    private func observe(_ wallet: UsdtWalletManager, id: ObjectIdentifier) {
        let current = withObservationTracking { wallet.balance } onChange: { [weak self, weak wallet] in
            Task { @MainActor in
                guard let self, let wallet else { return }
                self.observe(wallet, id: id)
            }
        }
        lock.withLock {
            if tracked == id {
                balance = current
            }
        }
    }

    func isTurnedOn() -> Bool {
        Env.isUsdtEnabled && UsdtPreference.isEnabled()
    }

    func spendableUnits() -> UInt64? {
        lock.withLock { balance }
    }

    func ownAddress() async throws -> String {
        try await wallet().receiveAddress()
    }

    /// The most a USDT payment of `units` may pay in fees, as the user reviews it: the request names no endpoint before
    /// Paykit picks one, and bitkit-core refuses a quote to the wallet's own address, so it is quoted to a fixed address
    /// that holds no USDT, the costliest kind of recipient.
    func feeCap(units: UInt64) async throws -> UInt64 {
        try await quote(recipient: Self.feeQuoteRecipient, units: units).maximumFee
    }

    static let feeQuoteRecipient = "0x7a3f09c51d2e4b86a0c3e5f7d9b1a2c4e6f80913"

    func quote(recipient: String, units: UInt64) async throws -> UsdtQuote {
        let amount = PaykitBitcoin.decimalString(units: units, digits: Int(PaykitUsdt.fractionDigits))
        return try await wallet().quote(recipient: recipient, amount: amount, destination: .arbitrum)
    }

    func send(_ quote: UsdtQuote) async throws {
        let wallet = try await wallet()
        do {
            try await wallet.send(quote)
        } catch let sendError {
            // Core stores a transfer before it submits it, so none stored means nothing went out.
            let stored: UsdtTransfer?
            do {
                stored = try await wallet.storedTransfer(quote.id)
            } catch {
                throw sendError
            }
            guard stored != nil else { throw PaykitRailError.notSent(PaykitWalletService.describe(sendError)) }
            throw sendError
        }
    }

    func transfer(id: String) async throws -> UsdtTransfer? {
        let wallet = try await wallet()
        await wallet.waitForTransfer(id)
        return try await wallet.storedTransfer(id)
    }

    func proof(transferId: String, binding: UsdtPaymentProofBinding) async throws -> UsdtPaymentProof? {
        try await wallet().paymentProof(quoteId: transferId, binding: binding)
    }

    func verify(binding: UsdtPaymentProofBinding, proof: UsdtPaymentProof) async throws -> UsdtVerifiedPayment? {
        try await wallet().verifyPayment(binding: binding, proof: proof)
    }

    private func wallet() async throws -> UsdtWalletManager {
        guard let wallet = await manager() else { throw PaykitUsdtRailError.unavailable }
        return wallet
    }
}
