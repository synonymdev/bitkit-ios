import BitkitCore
import Foundation
import Paykit

/// USDT on Arbitrum as Paykit names it: the endpoint, the amount in atomic units (6 digits), and the proof, an EIP-712
/// signature by the sending account over the payer's and the payee's identity.
enum PaykitUsdt {
    static let asset = "usdt"
    /// The currency one USDT is worth about one of.
    static let pegged = "usd"
    static let identifier = "usdt-arbitrum-address"
    static let fractionDigits: UInt32 = 6
    static let chainId = "42161"
    /// What a signature names as its app, request and reference, so none made for Paykit v0.1 counts here.
    static let bindingVersion = "paykit-v0.2"

    /// The signature of a payment's proof ties the sending account to the payer, so each payment shows who made it.
    static var endpointSupport: EndpointSupport {
        EndpointSupport(identifier: identifier, fractionDigits: fractionDigits, statesPayer: true)
    }

    // MARK: Amounts

    static func amount(units: UInt64) -> Amount {
        Amount(asset: asset, value: PaykitBitcoin.decimalString(units: units, digits: Int(fractionDigits)))
    }

    /// The exact atomic units of a USDT `amount`; nil for another asset, a fraction of a unit or a malformed value.
    static func units(_ amount: Amount) -> UInt64? {
        amount.asset == asset ? units(ofValue: amount.value) : nil
    }

    static func units(ofValue value: String) -> UInt64? {
        PaykitBitcoin.units(value, digits: Int(fractionDigits))
    }

    // MARK: Endpoint

    /// The Arbitrum address an endpoint payload names, lowercased; nil for anything but a bare address, whose letters are
    /// all lower case, all upper case or cased by its checksum (EIP-55).
    static func address(payload: String) -> String? {
        // Core trims what it is given, so the length is checked first.
        guard payload.utf8.count == 42, let address = try? usdtValidateRecipient(value: payload, destination: .arbitrum) else { return nil }
        return address.lowercased()
    }

    // MARK: Proof

    /// The Pubky ID that a signature names for `identity`, the 32 bytes Paykit hands over: the public key without a prefix.
    static func pubkyId(_ identity: Data) -> String? {
        try? pubkyPublicKeyFromBytes(bytes: identity)
    }

    /// What the payer signs and the payee checks: who paid whom, by their Pubky IDs. The request or attempt is left out, as
    /// the message that carries the proof names it, signed by the payer too.
    static func binding(payer: String, payee: String) -> UsdtPaymentProofBinding {
        UsdtPaymentProofBinding(
            payer: payer,
            payee: payee,
            paymentAppId: bindingVersion,
            paymentRequestId: bindingVersion,
            paymentReference: bindingVersion,
            paymentEndpointIdentifier: identifier,
            periodStartsAt: "",
            periodEndsAt: "",
            conversionQuoteId: ""
        )
    }

    /// The proof a USDT payment carries in `paykit.payment_proof`, encoded with sorted keys. It names one transfer.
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
            transactionHash = proof.transactionHash
            receiptLogIndex = proof.receiptLogIndex
            signature = proof.signature
        }

        /// Nil unless every member is spelled in the one way the profile allows, so one transfer has one name.
        init?(json: Data) {
            guard let proof = try? JSONDecoder().decode(Proof.self, from: json), proof.type == Self.type,
                  proof.chainId == PaykitUsdt.chainId, Self.isHex(proof.transactionHash, bytes: 32),
                  let logIndex = UInt32(proof.receiptLogIndex), String(logIndex) == proof.receiptLogIndex,
                  Self.isHex(proof.signature, bytes: 65)
            else { return nil }
            self = proof
        }

        private static func isHex(_ value: String, bytes: Int) -> Bool {
            value.utf8.count == 2 + 2 * bytes && value.hasPrefix("0x") && value.dropFirst(2).allSatisfy("0123456789abcdef".contains)
        }

        var core: UsdtPaymentProof {
            UsdtPaymentProof(chainId: chainId, transactionHash: transactionHash, receiptLogIndex: receiptLogIndex, signature: signature)
        }

        var json: Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return (try? encoder.encode(self)) ?? Data()
        }

        /// The transfer's log in its receipt, as core names a verified payment: UTF-8 of `42161:0x<hash>:<log index>`. One
        /// log is one settlement, whoever's attempt reports it.
        var settlementId: Data {
            Data("\(chainId):\(transactionHash):\(receiptLogIndex)".utf8)
        }
    }
}
