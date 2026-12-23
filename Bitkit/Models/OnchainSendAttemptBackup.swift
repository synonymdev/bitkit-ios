import CryptoKit
import Foundation

/// The unresolved on-chain send in the wallet backup, under `paykitPaymentState.activeOnchainAttempt`, as Bitkit has
/// always written it. Unsigned values are decimal strings on both platforms.
struct OnchainSendAttemptBackup: Codable, Equatable {
    struct Wallet: Codable, Equatable {
        let kind: String
        let network: String
        let binding: String
        let sourceIndex: String

        static func binding(storeId: String) -> String {
            SHA256.hash(data: Data(storeId.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        static func backupNamespace(index: Int) async throws -> Wallet {
            let storeId = try await VssStoreIdProvider.shared.getVssStoreId(walletIndex: index)
            return Wallet(kind: "software", network: Env.networkName, binding: binding(storeId: storeId), sourceIndex: String(index))
        }

        var originalWalletId: String? {
            guard let index = Int(sourceIndex), index >= 0, index <= Int(Int32.max), String(index) == sourceIndex else { return nil }
            return "node:\(network):\(WalletScope.default):\(index)"
        }
    }

    struct RequestID: Codable, Equatable {
        let paymentRequestId: String
        let counterparty: String
        let billingPeriodStartsAt: String?
    }

    struct Input: Codable, Equatable { let txid: String; let vout: String }
    struct Followup: Codable, Equatable {
        let feeSats: String
        let tags: [String]
        let contact: String?
        let createdAtMillis: String
        let channelId: String?
    }

    struct Transfer: Codable, Equatable {
        let txTotalSats: String
        let preTransferOnchainSats: String
        let originalOrderClientBalanceSats: String
        let originalOrderFeeSats: String
    }

    let version: Int
    let wallet: Wallet
    let attemptId: String
    var requestId: RequestID?
    let orderId: String?
    let payerIdentity: String?
    let address: String
    let amountSats: String
    let isMaxAmount: Bool
    let status: String
    let txid: String?
    let rejectionReason: String?
    let originalInputs: [Input]?
    let candidateTxids: [String]
    let feeRateSatsPerVByte: String
    let candidateFeeRates: [String: String]?
    /// Lets a release after a restore still outbid every candidate's absolute fee.
    let candidateMiningFees: [String: String]?
    let followup: Followup?
    let transfer: Transfer?
    /// A transfer to Spark's deposit address pays no order, so only this keeps it a transfer through a restore.
    let sparkFunding: Bool?
    /// How Bitkit Android writes the Paykit payment a send is, which this app writes as `requestId`.
    var paykitAttemptId: String?

    init(_ attempt: OnchainSendAttempt, wallet: Wallet) throws {
        guard attempt.walletId == wallet.originalWalletId else { throw Self.invalidBackup("On-chain attempt belongs to another backup wallet") }
        version = 1
        self.wallet = wallet
        attemptId = attempt.id.uuidString.lowercased()
        requestId = attempt.requestId.map(RequestID.init)
        orderId = attempt.orderId
        payerIdentity = attempt.recoveryContext?.paymentIdentity
        address = attempt.address
        amountSats = String(attempt.amountSats)
        isMaxAmount = attempt.isMaxAmount
        status = attempt.status.rawValue
        txid = attempt.txid?.lowercased()
        rejectionReason = attempt.rejectionReason
        originalInputs = attempt.recoveryContext.flatMap { recovery in
            recovery.inputs.isEmpty ? nil : recovery.inputs.map { Input(txid: $0.txid.lowercased(), vout: String($0.vout)) }
        }
        candidateTxids = attempt.recoveryContext?.candidateTxids.map { $0.lowercased() } ?? []
        let receiptCandidates = Set(candidateTxids)
        if let rates = attempt.recoveryContext?.candidateFeeRates {
            guard rates.allSatisfy({ Self.validTxid($0.key) && receiptCandidates.contains($0.key) && $0.value > 0 }) else {
                throw Self.invalidBackup("Invalid candidate fee rate association")
            }
            candidateFeeRates = rates.mapValues { String($0) }
        } else {
            candidateFeeRates = nil
        }
        candidateMiningFees = attempt.recoveryContext?.candidateFeeSats.flatMap { fees in
            let owned = fees.filter { receiptCandidates.contains($0.key.lowercased()) }
            return owned.isEmpty ? nil : Dictionary(uniqueKeysWithValues: owned.map { ($0.key.lowercased(), String($0.value)) })
        }
        feeRateSatsPerVByte = String(attempt.recoveryContext?.satsPerVbyte ?? attempt.followupContext?.feeRate ?? 0)
        guard attempt.followupContext?.createdAt.multipliedReportingOverflow(by: 1000).overflow != true else {
            throw Self.invalidBackup("Invalid local follow-up timestamp")
        }
        followup = attempt.followupContext.map {
            Followup(
                feeSats: String($0.feeSats),
                tags: $0.tags,
                contact: $0.contact,
                createdAtMillis: String($0.backupCreatedAtMillis ?? $0.createdAt.multipliedReportingOverflow(by: 1000).partialValue),
                channelId: $0.channelId
            )
        }
        transfer = try attempt.transferContext.map {
            guard let fee = $0.originalOrderFeeSats else { throw Self.invalidBackup("Missing original order fee") }
            return Transfer(txTotalSats: String($0.txTotalSats), preTransferOnchainSats: String($0.preTransferOnchainSats),
                            originalOrderClientBalanceSats: String($0.clientBalanceSats), originalOrderFeeSats: String(fee))
        }
        sparkFunding = attempt.isSparkFunding ? true : nil
    }

    /// The attempt this record holds, for `destination`, the wallet restoring it. A Paykit v0.1 request attempt comes back
    /// without its proof, which this version no longer keeps: its send can only be released or completed locally.
    func restored(wallet destination: Wallet) throws -> OnchainSendAttempt {
        guard version == 1, wallet.kind == "software", destination.kind == "software",
              ["bitcoin", "testnet", "signet", "regtest"].contains(wallet.network),
              wallet.network == destination.network, wallet.binding == destination.binding, Self.validTxid(wallet.binding),
              wallet.originalWalletId != nil, let destinationWalletId = destination.originalWalletId,
              let id = UUID(uuidString: attemptId), id.uuidString.lowercased() == attemptId,
              let state = OnchainSendAttempt.Status(rawValue: status), !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              requestId == nil && paykitAttemptId == nil || orderId == nil
        else { throw Self.invalidBackup("On-chain backup wallet or operation mismatch") }
        let amount: UInt64 = try Self.number(amountSats)
        guard amount > 0 else { throw Self.invalidBackup("Invalid on-chain backup amount") }
        let rate: UInt32 = try Self.number(feeRateSatsPerVByte)
        let inputs = try originalInputs.map { values in
            try values.map { input -> OnchainSendInput in
                guard Self.validTxid(input.txid) else { throw Self.invalidBackup("Invalid original input") }
                return try OnchainSendInput(txid: input.txid, vout: Self.number(input.vout))
            }
        }
        guard candidateTxids.allSatisfy(Self.validTxid), Set(candidateTxids).count == candidateTxids.count,
              inputs == nil ? candidateTxids.isEmpty && txid == nil && state == .pending :
              inputs?.isEmpty == false && Set(inputs ?? []).count == inputs?.count && !candidateTxids.isEmpty &&
              txid.map(candidateTxids.contains) == true && rate > 0,
              state != .accepted || txid != nil
        else { throw Self.invalidBackup("Invalid on-chain prepared receipt") }
        let rates = try candidateFeeRates.map { values in
            try values.mapValues { value -> UInt32 in
                let rate: UInt32 = try Self.number(value)
                guard rate > 0 else { throw Self.invalidBackup("Invalid candidate fee rate") }
                return rate
            }
        }
        guard rates?.keys.allSatisfy({ Self.validTxid($0) && candidateTxids.contains($0) }) != false else {
            throw Self.invalidBackup("Candidate fee does not belong to this operation")
        }
        let miningFees = try candidateMiningFees.map { values in
            try values.mapValues { value -> UInt64 in try Self.number(value) }
        }
        guard miningFees?.keys.allSatisfy({ Self.validTxid($0) && candidateTxids.contains($0) }) != false else {
            throw Self.invalidBackup("Candidate mining fee does not belong to this operation")
        }
        guard candidateTxids.dropFirst().allSatisfy({ rates?[$0] != nil }) else {
            throw Self.invalidBackup("Missing successor candidate fee rate")
        }
        if let original = candidateTxids.first, let originalRate = rates?[original], originalRate != rate {
            throw Self.invalidBackup("Conflicting original candidate fee rate")
        }
        let restoredRequest = try requestId.map { value in
            let startsAt = try value.billingPeriodStartsAt.map { timestamp in
                guard let date = BackupTimestamp.date(timestamp) else { throw Self.invalidBackup("Invalid Paykit timestamp") }
                return date
            }
            return OnchainSendRequestID(paymentRequestId: value.paymentRequestId, counterparty: value.counterparty,
                                        billingPeriodStartsAt: startsAt)
        } ?? paykitAttemptId.map(PaykitLivePaymentRails.requestId)
        let context = try followup.map { value -> OnchainSendFollowupContext in
            let milliseconds: UInt64 = try Self.number(value.createdAtMillis)
            return try OnchainSendFollowupContext(feeSats: Self.number(value.feeSats), feeRate: rate, tags: value.tags,
                                                  contact: value.contact, createdAt: milliseconds / 1000, backupCreatedAtMillis: milliseconds,
                                                  channelId: value.channelId)
        }
        let orderContext = try transfer.map { value -> OnchainSendTransferContext in
            let originalFee: UInt64 = try Self.number(value.originalOrderFeeSats)
            let transactionTotal: UInt64 = try Self.number(value.txTotalSats)
            guard orderId != nil, amount <= transactionTotal,
                  isMaxAmount ? amount >= originalFee : amount == originalFee
            else { throw Self.invalidBackup("Original transfer context mismatch") }
            return try OnchainSendTransferContext(clientBalanceSats: Self.number(value.originalOrderClientBalanceSats),
                                                  txTotalSats: transactionTotal,
                                                  preTransferOnchainSats: Self.number(value.preTransferOnchainSats),
                                                  originalOrderFeeSats: originalFee)
        }
        guard orderId == nil || orderContext != nil else { throw Self.invalidBackup("Missing original transfer context") }
        return OnchainSendAttempt(id: id, walletId: destinationWalletId, requestId: restoredRequest, orderId: orderId,
                                  address: address, amountSats: amount, isMaxAmount: isMaxAmount, status: state, txid: txid,
                                  rejectionReason: rejectionReason, localFollowupComplete: false,
                                  followupContext: context, transferContext: orderContext,
                                  recoveryContext: OnchainSendRecoveryContext(inputs: inputs ?? [], satsPerVbyte: rate,
                                                                              paymentIdentity: payerIdentity,
                                                                              candidateTxids: candidateTxids, candidateFeeRates: rates,
                                                                              candidateFeeSats: miningFees),
                                  sparkFunding: sparkFunding)
    }

    private static func validTxid(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { "0123456789abcdef".contains($0) }
    }

    private static func number<T: FixedWidthInteger & UnsignedInteger>(_ value: String) throws -> T {
        guard let parsed = T(value), String(parsed) == value else { throw invalidBackup("Invalid unsigned on-chain backup value") }
        return parsed
    }

    private static func invalidBackup(_ message: String) -> NSError {
        NSError(domain: "BackupService", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// The UTC timestamps Paykit v0.1 wrote, as `2025-01-01T00:00:00.123Z`: whole seconds plus 3, 6 or 9 fraction digits.
enum BackupTimestamp {
    static func string(_ date: Date) -> String {
        var seconds = date.timeIntervalSince1970.rounded(.down)
        var nanoseconds = Int(((date.timeIntervalSince1970 - seconds) * 1_000_000_000).rounded())
        if nanoseconds == 1_000_000_000 {
            seconds += 1
            nanoseconds = 0
        }
        let whole = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: seconds))
        guard nanoseconds != 0 else { return whole }
        var fraction = String(format: "%09d", nanoseconds)
        while fraction.hasSuffix("000") {
            fraction.removeLast(3)
        }
        return String(whole.dropLast()) + "." + fraction + "Z"
    }

    static func date(_ timestamp: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        guard let period = timestamp.firstIndex(of: ".") else { return formatter.date(from: timestamp) }
        guard let zone = timestamp[period...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) else { return nil }
        let fraction = timestamp[timestamp.index(after: period) ..< zone]
        guard !fraction.isEmpty, fraction.allSatisfy(\.isASCII), fraction.allSatisfy(\.isNumber),
              let whole = formatter.date(from: String(timestamp[..<period] + timestamp[zone...])),
              let nanoseconds = Int(String(fraction.prefix(9)).padding(toLength: 9, withPad: "0", startingAt: 0))
        else { return nil }
        // Added since 1970, as 3.2.0 did: `Date` counts from 2001, where the same fraction rounds to another instant.
        return Date(timeIntervalSince1970: whole.timeIntervalSince1970 + Double(nanoseconds) / 1_000_000_000)
    }
}

extension OnchainSendAttemptBackup.RequestID {
    init(_ id: OnchainSendRequestID) {
        self.init(
            paymentRequestId: id.paymentRequestId, counterparty: id.counterparty,
            billingPeriodStartsAt: id.billingPeriodStartsAt.map(BackupTimestamp.string)
        )
    }
}
