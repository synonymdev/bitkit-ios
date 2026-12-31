@testable import Bitkit
import XCTest

/// Support can ask a user to install version 3.2.1 again and restore there, so what this version writes under `WALLET` has
/// to stay readable for it: no field it needs goes, and no enum gets a value it does not know.
final class WalletBackupFormatTests: XCTestCase {
    private func fixture() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/wallet-backup/wallet-3.2.1.json"))
    }

    func testAFullWalletBackupOfTheVersionWithANodeIsReadAndWrittenWithAllItsFields() throws {
        let data = try fixture()
        let backup = try JSONDecoder().decode(WalletBackupV1.self, from: data)
        XCTAssertEqual(backup.transfers.count, 6)
        let sweeps = [String(repeating: "3", count: 64): String(repeating: "c", count: 64)]
        XCTAssertEqual(TransferService.savedSweeps(in: backup.transfers), sweeps)

        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(backup))
        try assertHolds(written, JSONSerialization.jsonObject(with: data), path: "WALLET")
    }

    func testVersion321ReadsWhatThisVersionWrites() throws {
        let backup = try JSONDecoder().decode(WalletBackupV1.self, from: fixture())
        let read = try JSONDecoder().decode(Version321.Wallet.self, from: JSONEncoder().encode(backup))

        XCTAssertEqual(read.transfers.map(\.type), [.toSpending, .manualSetup, .toSavings, .coopClose, .forceClose, .sparkExit])
        XCTAssertEqual(read.transfers.flatMap { ($0.sweepShares ?? [:]).values.map(\.channelSats) }, [48000])
        XCTAssertEqual(read.watchOnlyAccounts?.count, 1)
        XCTAssertEqual(read.paykitPaymentState?.pendingProofs.first?.kind, .onchain)
        XCTAssertEqual(read.paykitPaymentState?.activeOnchainAttempt?.candidateTxids.count, 2)
    }

    func testNoTransferTypeWasAdded() {
        for type in [Bitkit.TransferType.toSpending, .toSavings, .manualSetup, .forceClose, .coopClose, .sparkExit] {
            switch type {
            // A new case fails to compile here: version 3.2.1 cannot restore a backup that holds it
            case .toSpending, .toSavings, .manualSetup, .forceClose, .coopClose, .sparkExit: continue
            }
        }
    }

    private func assertHolds(_ written: Any?, _ expected: Any, path: String) throws {
        switch expected {
        case is NSNull: break
        case let expected as [String: Any]:
            let written = try XCTUnwrap(written as? [String: Any], path)
            for (key, value) in expected {
                try assertHolds(written[key], value, path: "\(path).\(key)")
            }
        case let expected as [Any]:
            let written = try XCTUnwrap(written as? [Any], path)
            XCTAssertEqual(written.count, expected.count, path)
            for (index, value) in expected.enumerated() where index < written.count {
                try assertHolds(written[index], value, path: "\(path)[\(index)]")
            }
        default:
            XCTAssertEqual(written as? NSObject, expected as? NSObject, path)
        }
    }
}

/// The `WALLET` backup as version 3.2.1 (fa8b448b3) reads it. Not to be changed with the app's own model. The types it names
/// from the app hold the same fields there.
private enum Version321 {
    struct Wallet: Decodable {
        let version: Int
        let createdAt: UInt64
        let transfers: [Transfer]
        let privatePaykitHighestReservedReceiveIndexByAddressType: [String: UInt32]?
        let paykitSdkBackupState: String?
        let watchOnlyAccounts: [WatchOnlyAccountRecord]?
        let watchOnlyAccountAllocationState: WatchOnlyAccountAllocationState?
        let usdtWallet: String?
        let paykitPaymentState: PaymentState?
        let publicPaykitLegacyAddresses: [String]?
    }

    enum TransferType: String, Decodable {
        case toSpending = "TO_SPENDING"
        case toSavings = "TO_SAVINGS"
        case manualSetup = "MANUAL_SETUP"
        case forceClose = "FORCE_CLOSE"
        case coopClose = "COOP_CLOSE"
        case sparkExit = "SPARK_EXIT"
    }

    struct Transfer: Decodable {
        struct Share: Decodable {
            let channelSats: UInt64
            let totalSats: UInt64
        }

        let id: String
        let type: TransferType
        let amountSats: UInt64
        let channelId: String?
        let fundingTxId: String?
        let lspOrderId: String?
        let isSettled: Bool
        let createdAt: UInt64
        let settledAt: UInt64?
        let claimableAtHeight: UInt32?
        let txTotalSats: UInt64?
        let preTransferOnchainSats: UInt64?
        let sweepShares: [String: Share]?
    }

    struct PaymentState: Decodable {
        let subscriptions: [String: PaykitPaymentStateBackup.Subscription]
        let pendingProofs: [Proof]
        let activeOnchainAttempt: Attempt?
        let usdt: PaykitUsdtStateBackup?
        let acceptedOneTimeRequests: [String: [RequestID]]?
        let allowances: PaykitAllowanceStateBackups?
        let sentReceipts: [String: [String]]?
    }

    struct RequestID: Decodable {
        let paymentRequestId: String
        let counterparty: String
        let billingPeriodStartsAt: String?
    }

    enum ProofKind: String, Decodable {
        case lightning = "bitcoin-bolt11-preimage"
        case onchain = "bitcoin-onchain-txid"
        case usdt = "erc20-transfer-eip712"
    }

    struct Proof: Decodable {
        struct Period: Decodable {
            let startsAt: String
            let endsAt: String
        }

        let identity: String
        let requestId: RequestID
        let paymentAppId: String
        let paymentEndpointIdentifier: String
        let kind: ProofKind
        let paymentStarted: Bool
        let paymentIdentifier: String?
        let proofData: String?
        let conversionQuoteId: String?
        let billingPeriod: Period?
        let allowanceId: String?
        let onchainAddress: String?
        let onchainAmountSats: UInt64?
        let onchainWalletId: String?
        let hardwareSignedTransaction: String?
        let hardwareMiningFeeSats: UInt64?
        let hardwareFeeRate: UInt64?
        let hardwareTotalSpent: UInt64?
        let hardwareDispatchAttempted: Bool?
        let privatePaymentListVersion: UInt64?
        let previousPrivatePaymentListVersion: UInt64?
        let onchainMatchingTransactionIdsBeforeAttempt: Set<String>
        let onchainAcceptanceVerified: Bool?
    }

    struct Attempt: Decodable {
        struct Wallet: Decodable {
            let kind: String
            let network: String
            let binding: String
            let sourceIndex: String
        }

        struct Input: Decodable {
            let txid: String
            let vout: String
        }

        struct Followup: Decodable {
            let feeSats: String
            let tags: [String]
            let contact: String?
            let createdAtMillis: String
            let channelId: String?
        }

        struct Transfer: Decodable {
            let txTotalSats: String
            let preTransferOnchainSats: String
            let originalOrderClientBalanceSats: String
            let originalOrderFeeSats: String
        }

        let version: Int
        let wallet: Wallet
        let attemptId: String
        let requestId: RequestID?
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
        let candidateMiningFees: [String: String]?
        let followup: Followup?
        let transfer: Transfer?
        let sparkFunding: Bool?
    }
}
