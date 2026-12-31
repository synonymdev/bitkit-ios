import BitkitCore
import Combine
import CryptoKit
import Foundation
import LDKNode
import Paykit

enum PaykitPaymentProofKind: String, Codable {
    case lightning = "bitcoin-bolt11-preimage"
    case onchain = "bitcoin-onchain-txid"
    case usdt = "erc20-transfer-eip712"

    init?(paymentEndpointIdentifier: String) {
        guard let method = PublicPaykitService.MethodId(rawValue: paymentEndpointIdentifier) else { return nil }
        self = method == .usdtArbitrum ? .usdt : method.onchainNetwork == nil ? .lightning : .onchain
    }
}

/// Checks that the Payment Proof Event Message a payment would send fits one Paykit message, so a request whose proof
/// could never be delivered is refused before anything is paid.
enum PaykitPaymentProofSize {
    /// The largest log index an ERC-20 receipt can carry, the 78-digit maximum of a uint256.
    static let longestUsdtLogIndex = "115792089237316195423570985008687907853269984665640564039457584007913129639935"

    /// The longest proof each rail produces: a 32-byte preimage or txid, or an ERC-20 proof with the largest log index.
    static func placeholderProof(for kind: PaykitPaymentProofKind) throws -> String {
        let values: [String: String] = switch kind {
        case .lightning, .onchain:
            ["data": String(repeating: "0", count: 64), "type": kind.rawValue]
        case .usdt:
            [
                "type": kind.rawValue,
                "chain_id": PaykitUsdt.chainId,
                "transaction_hash": "0x" + String(repeating: "0", count: 64),
                "receipt_log_index": longestUsdtLogIndex,
                "signature": "0x" + String(repeating: "0", count: 130),
            ]
        }
        return try String(decoding: JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), as: UTF8.self)
    }

    static func validate(
        paymentReference: String,
        paymentAppId: String,
        paymentEndpointIdentifier: String,
        billingPeriod: Paykit.BillingPeriod?,
        allowanceId: String?,
        conversionQuoteId: String?,
        kind: PaykitPaymentProofKind
    ) throws {
        let length: UInt32
        do {
            length = try Paykit.paymentProofEventLen(
                localAppId: PaykitSdkService.appId,
                paymentReference: Paykit.PaymentReference(text: paymentReference),
                submission: Paykit.PaymentProofSubmission(
                    billingPeriod: billingPeriod,
                    paymentAppId: paymentAppId,
                    paymentEndpointIdentifier: paymentEndpointIdentifier,
                    allowanceId: allowanceId,
                    conversionQuoteId: conversionQuoteId,
                    proof: Paykit.PrivateJsonObject(text: placeholderProof(for: kind))
                )
            )
        } catch {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        guard Int(length) <= PaykitSdkService.maximumMessageBytes else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
    }
}

/// Why an unresolved payment can be cancelled.
enum OnchainCancelOffer {
    case coinsSpentElsewhere
    case coinMissing
    case requestEnded
}

struct PaykitOnchainPaymentResolution: Hashable {
    let identity: String
    let requestId: PaykitPaymentRequest.ID
    let transactionId: String
    var walletId: String = WalletScope.default
}

protocol PaykitHardwareTransactionLookingUp: Sendable {
    func hasWallet(walletId: String) -> Bool
    func transactionDetail(walletId: String, txid: String) async throws -> TransactionDetail
}

struct PaykitHardwareTransactionLookup: PaykitHardwareTransactionLookingUp {
    func hasWallet(walletId: String) -> Bool {
        (try? HwWalletManager.persistedFundingAccount(walletId: walletId)) != nil
    }

    func transactionDetail(walletId: String, txid: String) async throws -> TransactionDetail {
        let account = try HwWalletManager.persistedFundingAccount(walletId: walletId)
        let electrumUrl = OnChainHwService.getElectrumUrl()
        let network = OnChainHwService.appDefaultCoinType
        return try await OnChainHwService.shared.getTransactionDetail(
            extendedKey: account.xpub, electrumUrl: electrumUrl, txid: txid,
            network: network, scriptType: account.accountType
        )
    }
}

struct PendingPaykitPaymentProof: Codable, Equatable {
    let identity: String
    let requestId: PaykitPaymentRequest.ID
    let paymentAppId: String
    let paymentEndpointIdentifier: String
    let kind: PaykitPaymentProofKind
    let billingPeriod: PaykitBillingPeriod?
    /// Set only for an automatic Allowance payment, from its succeeded attempt. Manual payments omit it.
    var allowanceId: String?
    var paymentStarted: Bool
    var paymentIdentifier: String?
    var proofData: String?
    var conversionQuoteId: String?
    var onchainAddress: String?
    var onchainAmountSats: UInt64?
    var onchainWalletId: String?
    /// Original signed candidate retained before hardware dispatch; never a payment proof.
    var hardwareSignedTransaction: String?
    var hardwareMiningFeeSats: UInt64?
    var hardwareFeeRate: UInt64?
    var hardwareTotalSpent: UInt64?
    var hardwareDispatchAttempted: Bool?
    /// Device-local navigation hint only; wallet backups intentionally omit it.
    var hardwareRefusedForNavigation: Bool? = false
    var privatePaymentListVersion: UInt64?
    var previousPrivatePaymentListVersion: UInt64?
    var onchainMatchingTransactionIdsBeforeAttempt: Set<String>?
    var onchainAcceptanceVerified: Bool?
    /// Device-local acknowledgement: backup restore reruns local activity proof.
    var onchainLocalFollowupComplete: Bool?
    /// Retain the bounded original proof until its payer consumes the local resolution.
    var onchainResolutionAwaitingConsumption: Bool? = false
    /// A Spark withdrawal pays this proof, so only that withdrawal's journal may complete or drop it.
    var sparkWithdrawal: Bool?

    var hasUnsupportedOnchainWallet: Bool {
        kind == .onchain && onchainWalletId != nil && onchainWalletId != WalletScope.default
    }

    var retainedHardwareRetry: RetainedHardwareOnchainPayment? {
        guard kind == .onchain, paymentStarted, hasUnsupportedOnchainWallet,
              hardwareRefusedForNavigation == true, hardwareDispatchAttempted == true,
              proofData == nil, onchainAcceptanceVerified != true,
              let raw = hardwareSignedTransaction, let txid = try? SignedTransactionId.fromHex(raw),
              txid == paymentIdentifier, let address = onchainAddress, !address.isEmpty,
              let amount = onchainAmountSats, amount > 0,
              let fee = hardwareMiningFeeSats, let rate = hardwareFeeRate, let spent = hardwareTotalSpent,
              spent >= amount, spent - amount == fee
        else { return nil }
        return RetainedHardwareOnchainPayment(
            signedTx: HwFundingSignedTx(serializedTx: raw, miningFeeSats: fee, feeRate: Float(rate), totalSpent: spent),
            hasAttemptedBroadcast: true, isRefusedForNavigation: true
        )
    }

    init(
        identity: String,
        requestId: PaykitPaymentRequest.ID,
        paymentAppId: String,
        paymentEndpointIdentifier: String,
        kind: PaykitPaymentProofKind,
        billingPeriod: PaykitBillingPeriod? = nil,
        allowanceId: String? = nil,
        paymentStarted: Bool = false,
        paymentIdentifier: String?,
        proofData: String?,
        conversionQuoteId: String? = nil,
        onchainAddress: String? = nil,
        onchainAmountSats: UInt64? = nil,
        onchainWalletId: String? = nil,
        onchainMatchingTransactionIdsBeforeAttempt: Set<String>? = nil,
        onchainAcceptanceVerified: Bool? = false,
        onchainLocalFollowupComplete: Bool? = false
    ) {
        self.identity = identity
        self.requestId = requestId
        self.paymentAppId = paymentAppId
        self.paymentEndpointIdentifier = paymentEndpointIdentifier
        self.kind = kind
        self.billingPeriod = billingPeriod
        self.allowanceId = allowanceId
        self.paymentStarted = paymentStarted
        self.paymentIdentifier = paymentIdentifier
        self.proofData = proofData
        self.conversionQuoteId = conversionQuoteId
        self.onchainAddress = onchainAddress
        self.onchainAmountSats = onchainAmountSats
        self.onchainWalletId = onchainWalletId
        self.onchainMatchingTransactionIdsBeforeAttempt = onchainMatchingTransactionIdsBeforeAttempt
        self.onchainAcceptanceVerified = onchainAcceptanceVerified
        self.onchainLocalFollowupComplete = onchainLocalFollowupComplete
    }
}

protocol PaykitPaymentProofStoring: Sendable {
    func load() async throws -> [PendingPaykitPaymentProof]
    func save(_ proofs: [PendingPaykitPaymentProof]) async throws
}

struct PaykitPaymentProofStore: PaykitPaymentProofStoring {
    private struct State: Codable {
        var proofs: [PendingPaykitPaymentProof]
    }

    func load() async throws -> [PendingPaykitPaymentProof] {
        guard let data = try Keychain.load(key: .paykitPendingPaymentProofs) else { return [] }
        return try JSONDecoder().decode(State.self, from: data).proofs
    }

    func save(_ proofs: [PendingPaykitPaymentProof]) async throws {
        guard !proofs.isEmpty else {
            try Keychain.delete(key: .paykitPendingPaymentProofs)
            return
        }
        try Keychain.upsert(
            key: .paykitPendingPaymentProofs,
            data: JSONEncoder().encode(State(proofs: proofs))
        )
    }
}

protocol PaykitPaymentProofSdkHandling: Sendable {
    func identityStatus() async throws -> Paykit.IdentityStatus?
    func paymentRequests() async throws -> [Paykit.PaymentRequestRecord]
    func readPaymentRequests(counterparty: String, expectedIdentity: String?) async throws -> Paykit.PaymentRequestRead
    func processOutboundPrivateMessages(
        counterparty: String, priority: PaykitSdkOperationLock.Priority, expectedIdentity: String?
    ) async throws -> Paykit.OutboundPrivateSendReport
    func submitPaymentProof(
        counterparty: String,
        paymentRequestId: String,
        proof: Paykit.PaymentProofSubmission,
        priority: PaykitSdkOperationLock.Priority
    ) async throws -> Paykit.PaymentRequestRecord
}

extension PaykitSdkService: PaykitPaymentProofSdkHandling {}

enum PaykitLightningPaymentProofStatus: Equatable {
    case pending
    case succeeded(preimage: String?)
    case failed
    case unknown
    /// The node has no payment history yet, as before it starts, so it can't say whether it knows the payment.
    case unavailable
}

protocol PaykitLightningPaymentProofLookingUp: Sendable {
    func status(paymentHash: String) async -> PaykitLightningPaymentProofStatus
}

struct PaykitLightningPaymentProofLookup: PaykitLightningPaymentProofLookingUp {
    func status(paymentHash: String) async -> PaykitLightningPaymentProofStatus {
        await Self.combined(
            ldk: Self.ldkStatus(paymentHash: paymentHash),
            rail: Self.railStatus(paymentHash: paymentHash),
            latestAttempt: LightningService.shared.attemptRail(paymentHash: paymentHash)
        )
    }

    /// One outcome from both rails, since an invoice retried on the other rail is listed by each. A settled payment is
    /// settled whichever rail paid it; otherwise the rail that carried the latest attempt decides, and without one known
    /// (after a restart) a pending attempt wins over a failed one.
    static func combined(
        ldk: PaykitLightningPaymentProofStatus,
        rail: PaykitLightningPaymentProofStatus,
        latestAttempt: LightningPaymentRail?
    ) -> PaykitLightningPaymentProofStatus {
        for status in [ldk, rail] {
            if case .succeeded = status {
                return status
            }
        }
        let latest: PaykitLightningPaymentProofStatus? = switch latestAttempt {
        case .ldk: ldk
        case .channelFree: rail
        case nil: nil
        }
        if let latest, latest != .unknown, latest != .unavailable {
            return latest
        }
        // A rail that can't list its payments may hold a live retry, so it outranks the other rail's failure.
        for wanted in [PaykitLightningPaymentProofStatus.pending, .unavailable, .failed] where ldk == wanted || rail == wanted {
            return wanted
        }
        return .unknown
    }

    private static func ldkStatus(paymentHash: String) async -> PaykitLightningPaymentProofStatus {
        guard let payments = await LightningService.shared.listPayments() else {
            return .unavailable
        }
        guard let payment = payments.first(where: {
            $0.id.caseInsensitiveCompare(paymentHash) == .orderedSame
        }), payment.direction == .outbound else {
            return .unknown
        }

        switch payment.status {
        case .pending:
            return .pending
        case .failed:
            return .failed
        case .succeeded:
            guard case let .bolt11(_, preimage, _, _, _) = payment.kind else { return .unknown }
            return .succeeded(preimage: preimage)
        }
    }

    /// Spark payments are not in LDK's list, so a proof whose completion event was missed settles from Spark's own record.
    /// Unavailable while Spark can't list its payments.
    static func railStatus(paymentHash: String) async -> PaykitLightningPaymentProofStatus {
        guard let payments = try? await LightningService.shared.channelFreeRailPayments() else {
            return .unavailable
        }
        guard let payment = ChannelFreeRailPayment.latestOutboundAttempt(payments, paymentHash: paymentHash) else {
            return .unknown
        }
        switch payment.status {
        case .pending: return .pending
        case .failed: return .failed
        case .succeeded: return .succeeded(preimage: payment.preimage)
        }
    }
}

private actor PaykitProofMutationLock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ operation: () async throws -> T) async rethrows -> T {
        if isLocked {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            isLocked = true
        }
        defer {
            if waiters.isEmpty {
                isLocked = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        return try await operation()
    }
}

actor PaykitPaymentProofService {
    static let shared = PaykitPaymentProofService()

    private static let proofStateChangedSubject = PassthroughSubject<Void, Never>()
    private static let onchainPaymentResolutionSubject = CurrentValueSubject<PaykitOnchainPaymentResolution?, Never>(nil)

    nonisolated static var proofStateChangedPublisher: AnyPublisher<Void, Never> {
        proofStateChangedSubject.eraseToAnyPublisher()
    }

    nonisolated static var onchainPaymentResolutionPublisher: AnyPublisher<PaykitOnchainPaymentResolution, Never> {
        onchainPaymentResolutionSubject.compactMap { $0 }.eraseToAnyPublisher()
    }

    private let sdk: any PaykitPaymentProofSdkHandling
    private let store: any PaykitPaymentProofStoring
    private let lightningPaymentLookup: any PaykitLightningPaymentProofLookingUp
    private let hardwareTransactionLookup: any PaykitHardwareTransactionLookingUp
    private let hardwareFollowup: @Sendable (PendingPaykitPaymentProof, TransactionDetail?) async throws -> Void
    private let attemptService: OnchainSendAttemptService
    /// The Spark exit a savings send may fund, read from its stores; nil when it cannot be read.
    private let sparkExit: @Sendable (OnchainSendAttempt) async -> SparkExitFundingRelease.Exit?
    private let logInfo: @Sendable (String) -> Void
    private let logWarning: @Sendable (String) -> Void
    private let mutationLock = PaykitProofMutationLock()
    private let submissionLock = PaykitProofMutationLock()
    private struct HardwareCompletionKey: Hashable {
        let identity: String
        let requestId: PaykitPaymentRequest.ID
        let walletId: String
    }

    private var hardwareCompletionsInProgress: Set<HardwareCompletionKey> = []

    private var hardwarePaymentsInProgress: Set<String> = []

    /// Own receipt loading through submission or pre-dispatch cleanup across recreated send sheets.
    /// Cancellation does not release ownership until the original coordinator has finished cleanup.
    func withHardwarePaymentOwnership<T>(walletId: String, operation: @MainActor () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard hardwarePaymentsInProgress.insert(walletId).inserted else {
            throw PaykitPaymentRequestError.operationInProgress
        }
        defer { hardwarePaymentsInProgress.remove(walletId) }
        return try await operation()
    }

    /// The hardware wallet ids that pending on-chain proofs are kept under.
    func hardwareWalletIds() async -> Set<String> {
        let proofs = await (try? loadProofs()) ?? []
        return Set(proofs.lazy.filter(\.hasUnsupportedOnchainWallet).compactMap(\.onchainWalletId))
    }

    /// Moves the pending on-chain proofs of `fromWalletId` onto `toWalletId`: a hardware wallet re-paired under a
    /// new id, whose payment would otherwise never be reconciled.
    func moveHardwareProofs(fromWalletId: String, toWalletId: String) async throws {
        try await mutationLock.withLock {
            var proofs = try await loadProofs()
            let moving = proofs.indices.filter { proofs[$0].hasUnsupportedOnchainWallet && proofs[$0].onchainWalletId == fromWalletId }
            guard !moving.isEmpty else { return }
            for index in moving {
                proofs[index].onchainWalletId = toWalletId
            }
            try await persist(proofs)
        }
    }

    func backupSnapshot() async throws -> [PaykitPaymentStateBackup.Proof] {
        try await store.load().map(PaykitPaymentStateBackup.Proof.init)
    }

    func backupSnapshot(wallet: PaykitPaymentStateBackup.ActiveOnchainAttempt.Wallet) async throws -> PaykitPaymentStateBackup {
        try await mutationLock.withLock {
            let proofs = try await store.load()
            let active = try await attemptService.backupSnapshot(wallet: wallet, proofs: proofs)
            // An attempt can clear before its proof cleanup acquires this lock. Defer that
            // transition gap instead of uploading a started proof without its recovery guard.
            for proof in proofs where proof.kind == .onchain && !proof.hasUnsupportedOnchainWallet &&
                proof.paymentStarted && proof.onchainAcceptanceVerified != true
            {
                guard active?.requestId?.restored(billingPeriod: proof.billingPeriod) == proof.requestId else {
                    throw OnchainSendAttemptError.unresolved
                }
            }
            guard try await store.load() == proofs else { throw OnchainSendAttemptError.unresolved }
            return try PaykitPaymentStateBackup(subscriptions: PaykitSubscriptionStateStore().backupSnapshot(),
                                                pendingProofs: proofs.map(PaykitPaymentStateBackup.Proof.init), activeOnchainAttempt: active,
                                                acceptedOneTimeRequests: PaykitPaymentRequestIdStore(key: .paykitAcceptedPaymentRequests)
                                                    .backupSnapshot(),
                                                allowances: PaykitAllowanceKeychainStore().backupSnapshot(),
                                                sentReceipts: PaykitOutboundDeliveryLog.shared.backupSnapshot())
        }
    }

    func restoreBackup(
        _ state: PaykitPaymentStateBackup,
        wallet: PaykitPaymentStateBackup.ActiveOnchainAttempt.Wallet,
        hasLedger: Bool = true
    ) async throws {
        let proofs = try state.pendingProofs.map { try $0.restored() }
        let restored = try state.activeOnchainAttempt.map { try $0.restored(wallet: wallet, proofs: proofs) }
        // Persist the block first. A later proof/SDK restore failure leaves the original guard intact.
        try await attemptService.restoreBackup(restored?.0)
        try await mutationLock.withLock { try await persist(restored?.1 ?? proofs) }
        try PaykitSubscriptionStateStore().restoreBackup(state.subscriptions)
        try PaykitPaymentRequestIdStore(key: .paykitAcceptedPaymentRequests).restoreBackup(state.acceptedOneTimeRequests ?? [:])
        if let allowances = state.allowances {
            PaykitAllowanceKeychainStore().restoreBackup(allowances, keepsLedgerFloors: hasLedger)
        }
        if let sentReceipts = state.sentReceipts {
            PaykitOutboundDeliveryLog.shared.restoreBackup(sentReceipts)
        }
    }

    func restoreBackup(_ proofs: [PaykitPaymentStateBackup.Proof]) async throws {
        let restoredProofs = try proofs.map { try $0.restored() }
        let unsupportedWalletProofCount = restoredProofs.filter {
            $0.hasUnsupportedOnchainWallet && $0.onchainWalletId.map { hardwareTransactionLookup.hasWallet(walletId: $0) } != true
        }.count
        if unsupportedWalletProofCount > 0 {
            logWarning("Retained \(unsupportedWalletProofCount) pending Paykit payment proof(s) for another wallet")
        }
        try await mutationLock.withLock { try await persist(restoredProofs) }
    }

    init(
        sdk: any PaykitPaymentProofSdkHandling = PaykitSdkService.shared,
        store: any PaykitPaymentProofStoring = PaykitPaymentProofStore(),
        lightningPaymentLookup: any PaykitLightningPaymentProofLookingUp = PaykitLightningPaymentProofLookup(),
        hardwareTransactionLookup: any PaykitHardwareTransactionLookingUp = PaykitHardwareTransactionLookup(),
        hardwareFollowup: @escaping @Sendable (PendingPaykitPaymentProof, TransactionDetail?) async throws -> Void = {
            try await PaykitPaymentProofService.restoreHardwareActivity($0, detail: $1)
        },
        attemptService: OnchainSendAttemptService = .shared,
        sparkExit: @escaping @Sendable (OnchainSendAttempt) async -> SparkExitFundingRelease.Exit? = {
            SparkExitFundingRelease.storedExit(for: $0)
        },
        logInfo: @escaping @Sendable (String) -> Void = {
            Logger.info($0, context: "PaykitPaymentProof")
        },
        logWarning: @escaping @Sendable (String) -> Void = {
            Logger.warn($0, context: "PaykitPaymentProof")
        }
    ) {
        self.sdk = sdk
        self.store = store
        self.lightningPaymentLookup = lightningPaymentLookup
        self.hardwareTransactionLookup = hardwareTransactionLookup
        self.hardwareFollowup = hardwareFollowup
        self.attemptService = attemptService
        self.sparkExit = sparkExit
        self.logInfo = logInfo
        self.logWarning = logWarning
    }

    func prepare(
        request: PaykitPaymentRequest,
        paymentAppId: String,
        paymentEndpointIdentifier: String,
        kind: PaykitPaymentProofKind,
        paymentTerms: PaykitRequestPricing.Payment? = nil,
        allowanceId: String? = nil
    ) async throws {
        if try await attemptService.hasAttempt(for: request.id) {
            if kind == .onchain,
               try await attemptService.acceptedTransactionId(for: request.id, paymentIdentity: currentIdentity()) != nil
            {
                return
            }
            throw PaykitPaymentRequestError.operationInProgress
        }
        var proof = try await pendingProof(
            request: request,
            paymentAppId: paymentAppId,
            paymentEndpointIdentifier: paymentEndpointIdentifier,
            kind: kind
        )
        guard let method = PublicPaykitService.MethodId(rawValue: paymentEndpointIdentifier) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        let payment = try request.payment(using: method, quoteId: paymentTerms?.quoteId)
        guard payment.isValid(at: Date()), paymentTerms == nil || payment == paymentTerms else {
            throw PaykitPaymentRequestError.amountMismatch
        }
        proof.conversionQuoteId = payment.quoteId
        if kind == .onchain {
            proof.onchainAmountSats = payment.amount.atomic
        }
        proof.allowanceId = allowanceId
        try PaykitPaymentProofSize.validate(
            paymentReference: request.paymentReference,
            paymentAppId: proof.paymentAppId,
            paymentEndpointIdentifier: proof.paymentEndpointIdentifier,
            billingPeriod: proof.billingPeriod?.sdkValue,
            allowanceId: proof.allowanceId,
            conversionQuoteId: proof.conversionQuoteId,
            kind: kind
        )
        try await mutationLock.withLock { try await prepareLocked(request: request, proof: proof) }
    }

    private func prepareLocked(request: PaykitPaymentRequest, proof: PendingPaykitPaymentProof) async throws {
        if try await attemptService.hasAttempt(for: request.id) {
            if proof.kind == .onchain, try await attemptService.acceptedTransactionId(for: request.id, paymentIdentity: proof.identity) != nil {
                return
            }
            throw PaykitPaymentRequestError.operationInProgress
        }
        var pendingProofs = try await loadProofs()
        guard !pendingProofs.contains(where: {
            PubkyPublicKeyFormat.matches($0.identity, proof.identity) &&
                (($0.requestId == request.id && ($0.paymentStarted || $0.paymentIdentifier != nil || $0.proofData != nil)) ||
                    (PubkyPublicKeyFormat.matches($0.requestId.counterparty, request.counterparty) &&
                        $0.hardwareSignedTransaction != nil && $0.onchainAcceptanceVerified != true))
        }) else {
            throw PaykitPaymentRequestError.operationInProgress
        }
        pendingProofs.removeAll {
            PubkyPublicKeyFormat.matches($0.identity, proof.identity) &&
                $0.requestId == request.id &&
                !$0.hasUnsupportedOnchainWallet &&
                !$0.paymentStarted &&
                $0.paymentIdentifier == nil &&
                $0.proofData == nil
        }
        pendingProofs.append(proof)
        try await persist(pendingProofs)
    }

    private func pendingProof(
        request: PaykitPaymentRequest,
        paymentAppId: String,
        paymentEndpointIdentifier: String,
        kind: PaykitPaymentProofKind
    ) async throws -> PendingPaykitPaymentProof {
        guard request.acceptedPaymentEndpointIdentifiers.contains(paymentEndpointIdentifier),
              Self.endpoint(paymentEndpointIdentifier, supports: kind)
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        let read = try await sdk.readPaymentRequests(counterparty: request.counterparty, expectedIdentity: nil)
        guard let identityStatus = read.identityStatus,
              identityStatus.capability == .privateLinkCapable,
              let publicKey = identityStatus.publicKey,
              let identity = PubkyPublicKeyFormat.normalized(publicKey)
        else {
            throw PaykitPaymentRequestError.requestUnavailable
        }

        if read.paymentRequests.contains(where: { record in
            guard record.localRole == .payer,
                  record.paymentRequestId == request.paymentRequestId,
                  PubkyPublicKeyFormat.matches(record.counterparty, request.counterparty)
            else { return false }
            return (request.billingPeriod == nil && record.state == .proofSubmitted) || record.paymentProofs.contains {
                Self.billingPeriod($0.billingPeriod, matches: request.billingPeriod)
            }
        }) {
            throw PaykitPaymentRequestError.operationInProgress
        }

        return PendingPaykitPaymentProof(
            identity: identity,
            requestId: request.id,
            paymentAppId: paymentAppId,
            paymentEndpointIdentifier: paymentEndpointIdentifier,
            kind: kind,
            billingPeriod: request.billingPeriod,
            paymentIdentifier: nil,
            proofData: nil
        )
    }

    func associateLightningPayment(_ request: PaykitPaymentRequest, paymentHash: String) async throws {
        let identity = try await currentIdentity()
        try await mutationLock.withLock {
            try await associateLightningPaymentLocked(request, paymentHash: paymentHash, identity: identity)
        }
    }

    private func associateLightningPaymentLocked(_ request: PaykitPaymentRequest, paymentHash: String, identity: String) async throws {
        if try await attemptService.hasAttempt(for: request.id) {
            throw PaykitPaymentRequestError.operationInProgress
        }
        guard Self.isHex(paymentHash, byteCount: 32) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }

        var pendingProofs = try await loadProofs()
        guard let index = pendingProofs.lastIndex(where: {
            PubkyPublicKeyFormat.matches($0.identity, identity) &&
                $0.requestId == request.id &&
                $0.kind == .lightning &&
                !$0.paymentStarted &&
                $0.paymentIdentifier == nil &&
                $0.proofData == nil
        }) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        pendingProofs[index].paymentStarted = true
        pendingProofs[index].paymentIdentifier = paymentHash.lowercased()
        try await persist(pendingProofs)
    }

    func onchainPaymentIdentity(requestId: PaykitPaymentRequest.ID) async throws -> String {
        let identity = try await currentIdentity()
        guard try await loadProofs().contains(where: {
            PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                $0.kind == .onchain && !$0.hasUnsupportedOnchainWallet
        }) else { throw PaykitPaymentRequestError.requestUnavailable }
        return identity
    }

    func authorizeOnchainRecovery(
        _ attempt: OnchainSendAttempt, restoreStartedProof: Bool = true
    ) async throws -> (request: PaykitPaymentRequest, paymentDeadline: PaykitPreciseInstant?) {
        guard let requestId = attempt.requestId, let payer = attempt.recoveryContext?.paymentIdentity else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        try await requireRecoveryPayer(payer)
        guard let proof = try await loadProofs().last(where: {
                  PubkyPublicKeyFormat.matches($0.identity, payer) && $0.requestId == requestId && $0.kind == .onchain
              }),
              !proof.hasUnsupportedOnchainWallet, proof.onchainAcceptanceVerified != true, proof.proofData == nil,
              proof.onchainAddress == nil || proof.onchainAddress == attempt.address,
              proof.onchainAmountSats == nil || proof.onchainAmountSats == attempt.amountSats,
              proof.paymentIdentifier == nil || attempt.containsCandidate(proof.paymentIdentifier)
        else { throw PaykitPaymentRequestError.operationInProgress }
        let record = try await payerRecord(requestId)
        let now = Date()
        let request: PaykitPaymentRequest
        if let period = proof.billingPeriod {
            request = try Self.recurringRequest(record, period: period, now: now)
        } else {
            guard let original = PaykitPaymentRequest(record: record, now: now) else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            request = original
        }
        guard request.id == requestId, request.matchesOnchainPayment(proof, amountSats: attempt.amountSats), !request.requiresAcceptance,
              request.acceptedPaymentEndpointIdentifiers.contains(proof.paymentEndpointIdentifier),
              !request.isExpired(at: Date()), record.state != .proofSubmitted,
              !record.paymentProofs.contains(where: { Self.billingPeriod($0.billingPeriod, matches: proof.billingPeriod) })
        else { throw PaykitPaymentRequestError.requestUnavailable }
        try await requireRecoveryPayer(payer)
        if restoreStartedProof && !proof.paymentStarted {
            // Receipt persistence can precede a crash before the first proof-start write.
            // Restore only this original approved request; never accept/consume a new one.
            try await mutationLock.withLock {
                var proofs = try await loadProofs()
                guard let index = proofs.lastIndex(of: proof) else { throw PaykitPaymentRequestError.operationInProgress }
                proofs[index].paymentStarted = true
                proofs[index].onchainAddress = attempt.address
                proofs[index].onchainAmountSats = attempt.amountSats
                try await persist(proofs)
            }
        }
        return try (request, request.submissionDeadline(quoteId: proof.conversionQuoteId))
    }

    private func payerRecord(_ requestId: PaykitPaymentRequest.ID) async throws -> Paykit.PaymentRequestRecord {
        guard let record = try await sdk.paymentRequests().first(where: {
            $0.localRole == .payer && $0.paymentRequestId == requestId.paymentRequestId &&
                PubkyPublicKeyFormat.matches($0.counterparty, requestId.counterparty)
        }) else { throw PaykitPaymentRequestError.requestUnavailable }
        return record
    }

    private static func recurringRequest(
        _ record: Paykit.PaymentRequestRecord, period: PaykitBillingPeriod, now: Date
    ) throws -> PaykitPaymentRequest {
        guard let subscription = PaykitSubscription(record: record), subscription.isPayer,
              subscription.isActive(at: now),
              subscription.recurrence.unit.isSupported, subscription.recurrence.canMaterializePeriods,
              period.startsAt <= now, subscription.recurrence.contains(period)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        return PaykitPaymentRequest(subscription: subscription, billingPeriod: period, lifecycleState: .activeRecurring)
    }

    /// As `authorizeOnchainRecovery`, for a payment that was accepted once: its proof may be written, and delivered.
    ///
    /// A delivered proof is only in the request's record, an earlier one in the store. Every proof of the request and
    /// billing period, in either place, must name one of the payment's transactions, and one has to: a proof of another
    /// payment means that the request is paid without this one. Changes no proof.
    func authorizeClosedOnchainPayment(
        _ attempt: OnchainSendAttempt
    ) async throws -> (request: PaykitPaymentRequest, paymentDeadline: PaykitPreciseInstant?) {
        guard let requestId = attempt.requestId, let payer = attempt.recoveryContext?.paymentIdentity else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        try await requireRecoveryPayer(payer)
        // The app can end between the note of an attempt and the start of its proof, so the attempt is asked too
        if let open = try await attemptService.unresolvedAttempt(walletId: attempt.walletId), open.requestId == requestId,
           open.txid.map(attempt.containsCandidate) != true
        {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        let record = try await payerRecord(requestId)
        // A proof is marked as started before its payment goes out, so one that is not belongs to no payment, except to an
        // open attempt whose proof was not marked yet, which the check above refuses. `prepare` replaces such a proof too
        let stored = try await loadProofs().filter {
            PubkyPublicKeyFormat.matches($0.identity, payer) && $0.requestId == requestId &&
                ($0.paymentStarted || $0.paymentIdentifier != nil || $0.proofData != nil || $0.hasUnsupportedOnchainWallet ||
                    $0.hardwareSignedTransaction != nil)
        }
        var delivered: [(proof: Paykit.PaymentProofRecord, period: PaykitBillingPeriod?)] = []
        for proof in record.paymentProofs {
            let period = proof.billingPeriod.flatMap { PaykitBillingPeriod(sdkPeriod: $0) }
            guard proof.billingPeriod == nil || period != nil else { throw PaykitPaymentRequestError.requestUnavailable }
            if period?.startsAt == requestId.billingPeriodStartsAt {
                delivered.append((proof, period))
            }
        }
        var named: [String] = []
        for proof in stored {
            guard proof.kind == .onchain, !proof.hasUnsupportedOnchainWallet,
                  proof.onchainAddress == nil || proof.onchainAddress == attempt.address,
                  proof.onchainAmountSats == nil || proof.onchainAmountSats == attempt.amountSats
            else { throw PaykitPaymentRequestError.requestUnavailable }
            let txids = [proof.paymentIdentifier, proof.proofData].compactMap { $0 }
            // A payment may have started for it whose transaction was not noted
            guard !txids.isEmpty else { throw PaykitPaymentRequestError.requestUnavailable }
            named += txids
        }
        for (proof, _) in delivered {
            guard let values = Self.proofValues(proof.proof.exportText()), values["type"] == PaykitPaymentProofKind.onchain.rawValue,
                  let txid = values["data"]
            else { throw PaykitPaymentRequestError.requestUnavailable }
            named.append(txid)
        }
        guard !named.isEmpty, named.allSatisfy({ attempt.containsCandidate($0) }),
              let endpoint = stored.last?.paymentEndpointIdentifier ?? delivered.last?.proof.paymentEndpointIdentifier,
              let method = PublicPaykitService.MethodId(rawValue: endpoint)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        let quoteId = stored.last.map(\.conversionQuoteId) ?? delivered.last?.proof.conversionQuoteId

        let now = Date()
        let request: PaykitPaymentRequest
        if requestId.billingPeriodStartsAt != nil {
            guard let period = stored.last?.billingPeriod ?? delivered.last?.period else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            request = try Self.recurringRequest(record, period: period, now: now)
        } else {
            guard let original = PaykitPaymentRequest(historyRecord: record, now: now),
                  original.lifecycleState == .accepted || original.lifecycleState == .proofSubmitted
            else { throw PaykitPaymentRequestError.requestUnavailable }
            request = original
        }
        guard request.id == requestId, request.matchesOnchainPayment(amountSats: attempt.amountSats, method: method, quoteId: quoteId),
              request.acceptedPaymentEndpointIdentifiers.contains(endpoint), !request.isExpired(at: now)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        try await requireRecoveryPayer(payer)
        return try (request, request.submissionDeadline(quoteId: quoteId))
    }

    /// Whether Send Pending offers to end the unresolved payment: its request has ended, or a confirmed transaction
    /// that is none of its own spent one of its coins without paying its address, which the caller has looked up.
    func onchainCancelIsOffered(_ attempt: OnchainSendAttempt, coinsSpentElsewhere: Bool) async -> Bool {
        if coinsSpentElsewhere {
            return true
        }
        return attempt.canBeAbandoned ? await (try? onchainRequestHasEnded(attempt)) == true : false
    }

    /// Why Send Pending offers to end the unresolved payment now, or nil when it does not.
    func onchainCancelOffer(
        _ attempt: OnchainSendAttempt, coinsSpentElsewhere: Bool, wallet: any OnchainSendWallet
    ) async -> OnchainCancelOffer? {
        if !coinsSpentElsewhere, await canCancelWithRemainingCoins(attempt, wallet: wallet) {
            return .coinMissing
        }
        guard await onchainCancelIsOffered(attempt, coinsSpentElsewhere: coinsSpentElsewhere) else { return nil }
        return coinsSpentElsewhere ? .coinsSpentElsewhere : .requestEnded
    }

    /// Whether the request behind an unresolved payment can no longer be paid: the payee ended it, or its deadline
    /// passed. A cancel only spends the payment's coins back to the wallet after showing that none of its
    /// transactions reached the network, so a request without a payer or without a record also counts as ended, and
    /// one whose record carries a proof does once its deadline has passed.
    func onchainRequestHasEnded(_ attempt: OnchainSendAttempt, now: Date = Date()) async throws -> Bool {
        // Blocktank no longer sells channels, so an unpaid order has ended.
        if attempt.isBlocktankFunding {
            return attempt.canBeAbandoned
        }
        if attempt.mayFundSparkExit {
            return try await sparkExitFundingHasEnded(attempt)
        }
        guard attempt.canBeAbandoned, let requestId = attempt.requestId else { return false }
        guard let payer = attempt.recoveryContext?.paymentIdentity else { return true }
        try await requireRecoveryPayer(payer)
        if attempt.releaseApproved == true {
            return true
        }
        guard let record = try await sdk.paymentRequests().first(where: {
            $0.localRole == .payer && $0.paymentRequestId == requestId.paymentRequestId &&
                PubkyPublicKeyFormat.matches($0.counterparty, requestId.counterparty)
        }) else { return true }
        if requestId.billingPeriodStartsAt != nil {
            return try await recurringPeriodHasEnded(record, requestId: requestId, payer: payer, now: now)
        }
        guard record.paymentProofs.isEmpty else {
            return PaykitPaymentRequest(historyRecord: record, now: now)?.isExpired(at: now) == true
        }
        switch record.state {
        case .proposalExpired, .rejected, .canceled:
            return true
        case .proposed, .accepted, .activeRecurring:
            guard let request = PaykitPaymentRequest(historyRecord: record, now: now) else { return false }
            if request.isExpired(at: now) {
                return true
            }
            let quoteId = try await loadProofs().last(where: {
                PubkyPublicKeyFormat.matches($0.identity, payer) && $0.requestId == requestId && $0.kind == .onchain
            })?.conversionQuoteId
            guard quoteId != nil, let deadline = try? request.submissionDeadline(quoteId: quoteId) else { return false }
            return deadline < PaykitPreciseInstant(date: now)
        default:
            return false
        }
    }

    /// Whether `attempt` pays a Spark exit's funding address, current or earlier, or the exit cannot be read: Send Pending
    /// pays it again only while the exit still asks for it, and offers its release once the exit no longer does.
    func isSparkExitFunding(_ attempt: OnchainSendAttempt) async -> Bool {
        guard attempt.mayFundSparkExit else { return false }
        // An approved release is finished from here, even once the exit's record is gone.
        if attempt.releaseApproved == true {
            return true
        }
        guard let exit = await sparkExit(attempt) else { return true }
        return SparkExitFundingRelease.isExitFunding(attempt, exit: exit)
    }

    /// A savings send to a Spark exit's funding address has ended once that exit no longer needs it. One whose
    /// transaction the exit adopted landed, so it never ends, even after a release was approved.
    private func sparkExitFundingHasEnded(_ attempt: OnchainSendAttempt) async throws -> Bool {
        guard attempt.canBeAbandoned, let exit = await sparkExit(attempt) else { return false }
        if attempt.releaseApproved == true {
            return !SparkExitFundingRelease.isAdopted(attempt, exit: exit)
        }
        return SparkExitFundingRelease.exitNoLongerNeeds(attempt, exit: exit)
    }

    private func recurringPeriodHasEnded(
        _ record: Paykit.PaymentRequestRecord, requestId: PaykitPaymentRequest.ID, payer: String, now: Date
    ) async throws -> Bool {
        let periodStartsAt = requestId.billingPeriodStartsAt
        guard !record.paymentProofs.contains(where: {
            $0.billingPeriod.flatMap { PaykitPreciseInstant(timestamp: $0.startsAt)?.date } == periodStartsAt
        }) else { return false }
        let proof = try await loadProofs().last(where: {
            PubkyPublicKeyFormat.matches($0.identity, payer) && $0.requestId == requestId && $0.kind == .onchain
        })
        switch record.state {
        case .canceled, .rejected:
            return true
        case .activeRecurring:
            guard let proof, let period = proof.billingPeriod, let subscription = PaykitSubscription(record: record)
            else { return false }
            let request = PaykitPaymentRequest(subscription: subscription, billingPeriod: period, lifecycleState: .activeRecurring)
            if subscription.isExpired(at: now) || request.isExpired(at: now) {
                return true
            }
            guard proof.conversionQuoteId != nil,
                  let deadline = try? request.submissionDeadline(quoteId: proof.conversionQuoteId)
            else { return false }
            return deadline < PaykitPreciseInstant(date: now)
        default:
            return false
        }
    }

    /// Ends an unresolved payment that can no longer be paid.
    ///
    /// When a confirmed transaction that is none of the payment's spent one of its coins without paying its address,
    /// no transaction of the payment can confirm: the payment ends at once, whatever its kind, and nothing is sent. So it
    /// does when a coin all of them spend is gone for good.
    ///
    /// Otherwise the payment's request must have ended. After a fresh sync shows that none of its transactions
    /// reached the network, the original's coins are spent back to the wallet at a higher fee, so no candidate can
    /// confirm. The guard and the started proof stay until that release is accepted or the wallet sees it.
    ///
    /// When a coin is missing, the coins that are left are sent back, see `cancelWithRemainingCoins`.
    func abandonUnbroadcastOnchainPayment(
        context: OnchainSendPendingContext,
        wallet: any OnchainSendWallet,
        approveRelease: (PreparedOnchainSend) async throws -> Void
    ) async throws {
        guard try await attemptService.pendingAttempt(context: context)?.status != .accepted else {
            throw OnchainSendAttemptError.unresolved
        }
        // The wallet is read first: a payment found there is settled, never cancelled.
        if try await attemptService.settle(using: wallet) != nil {
            throw OnchainSendAbandonError.mayStillConfirm
        }
        // Read after the settle, which may have recorded that the transaction was handed over.
        guard var attempt = try await attemptService.pendingAttempt(context: context), attempt.status != .accepted
        else { throw OnchainSendAttemptError.unresolved }
        if try await OnchainSendAttemptService.isSpentWithoutPayment(attempt, wallet: wallet) {
            try await finishRelease(attempt, context: context)
            return
        }
        if await OnchainSendAttemptService.isReleaseWaiting(attempt, wallet: wallet) {
            throw OnchainSendAbandonError.releasePending
        }
        if await canCancelWithRemainingCoins(attempt, wallet: wallet) {
            return try await cancelWithRemainingCoins(attempt, wallet: wallet, approveRelease: approveRelease)
        }
        guard attempt.canBeAbandoned else { throw OnchainSendAttemptError.unresolved }
        guard try await onchainRequestHasEnded(attempt) else { throw OnchainSendAbandonError.requestOpen }
        // One that waited for a block and is not out any more ended nothing
        if attempt.releaseWaitsForBlock != true, let releaseTxid = attempt.releaseTxid,
           case .accepted = try await wallet.broadcastStatus(txids: [releaseTxid])
        {
            try await finishRelease(attempt, context: context)
            return
        }
        guard try await wallet.candidatesNeverReachedNetwork(attempt) else { throw OnchainSendAbandonError.mayStillConfirm }
        // Approve before anything changes, so a cancel cut short after the proof is removed can still finish.
        if attempt.releaseApproved != true {
            attempt = try await attemptService.approveRelease(attempt)
        }
        let released = try await sendRelease(
            wallet.prepareCancel(attempt), of: attempt, waitsForBlock: false, approveRelease: approveRelease
        )
        try await finishRelease(released, context: context)
    }

    /// Whether the coins that are left can cancel `attempt`. False as well when the wallet cannot tell.
    func canCancelWithRemainingCoins(_ attempt: OnchainSendAttempt, wallet: any OnchainSendWallet) async -> Bool {
        guard attempt.canCancelWithRemainingCoins else { return false }
        return await (try? wallet.canCancelWithRemainingCoins(attempt, syncsFirst: false)) == true
    }

    /// Sends the coins that are left back to the wallet, for a payment of any kind, also while its request is open. The
    /// attempt and its proof stay until this cancel or the payment is in a block: a node that kept a version can still
    /// mine it, and a request without its proof could be paid a second time before that.
    private func cancelWithRemainingCoins(
        _ attempt: OnchainSendAttempt, wallet: any OnchainSendWallet, approveRelease: (PreparedOnchainSend) async throws -> Void
    ) async throws {
        guard try await wallet.canCancelWithRemainingCoins(attempt, syncsFirst: true) else { throw OnchainSendAbandonError.mayStillConfirm }
        _ = try await sendRelease(
            wallet.prepareCancelWithRemainingCoins(attempt), of: attempt, waitsForBlock: true, approveRelease: approveRelease
        )
    }

    /// Ends the open attempt once its cancel with the remaining coins is in a block, or another transaction that does not
    /// pay its address is. Asked after each sync. Any other attempt is left to the user.
    @discardableResult
    func endConfirmedCancel(wallet: any OnchainSendWallet) async -> Bool {
        do {
            guard let attempt = try await attemptService.journalAttempt(), attempt.releaseWaitsForBlock == true,
                  attempt.walletId == OnchainSendAttemptService.walletId(index: wallet.currentWalletIndex),
                  try await OnchainSendAttemptService.isSpentWithoutPayment(attempt, wallet: wallet)
            else { return false }
            let context = OnchainSendPendingContext(attemptId: attempt.id, walletId: attempt.walletId, txid: attempt.txid)
            try await finishRelease(attempt, context: context)
            return true
        } catch {
            Logger.warn(
                "Could not end a cancelled on-chain payment: \(OnchainWalletService.redacted(error))", context: "PaykitPaymentProofService"
            )
            return false
        }
    }

    /// Asks for the approval of `prepared`, saves it as the release of `attempt` and sends it. Returns once it was accepted.
    private func sendRelease(
        _ prepared: PreparedOnchainSend, of attempt: OnchainSendAttempt, waitsForBlock: Bool,
        approveRelease: (PreparedOnchainSend) async throws -> Void
    ) async throws -> OnchainSendAttempt {
        var attempt = attempt
        // From here to the broadcast, every exit frees the coins of the release.
        do {
            guard OnchainSendAttemptService.releaseOutbids(prepared, attempt) else { throw OnchainSendAttemptError.retryConstruction }
            try await approveRelease(prepared)
            attempt = try await attemptService.recordRelease(attempt, txid: prepared.txid, waitsForBlock: waitsForBlock)
        } catch {
            // A second cancel can build the release that the first one is sending: that one keeps its coins.
            if await !attemptService.releaseMayBeOut(txid: prepared.txid) {
                await prepared.release()
            }
            throw error
        }
        let outcome: OnchainSendOutcome
        do {
            outcome = try await attemptService.broadcastRelease(attempt, prepared)
        } catch is PreparedOnchainSendNotSubmitted {
            // The release was not sent. A conflicting candidate may be in a mempool; the cancel is offered again.
            await prepared.release()
            try? await attemptService.forgetRelease(attempt)
            throw OnchainSendAbandonError.mayStillConfirm
        } catch {
            // The release may be out. Its ID is saved, so a later cancel finishes once the wallet knows it.
            throw OnchainSendAbandonError.releasePending
        }
        switch outcome {
        case .accepted:
            return attempt
        case .rejected:
            // A conflicting candidate may be in a mempool; keep the guard until a sync resolves it.
            try? await attemptService.forgetRelease(attempt)
            throw OnchainSendAbandonError.mayStillConfirm
        case .unknown:
            throw OnchainSendAbandonError.releasePending
        }
    }

    /// Removes the started proof, then the attempt, so a crash in between leaves an attempt a later cancel finishes.
    /// An attempt without a payer has no proof this device could have started, so it ends without that step.
    private func finishRelease(_ attempt: OnchainSendAttempt, context: OnchainSendPendingContext) async throws {
        guard let requestId = attempt.requestId, let payer = attempt.recoveryContext?.paymentIdentity else {
            // Only a request's payment has a Shop proof to remove.
            try await mutationLock.withLock {
                guard try await attemptService.pendingAttempt(context: context) == attempt else { throw OnchainSendAttemptError.unresolved }
                try await attemptService.closeUnpayable(attempt)
            }
            logInfo("Ended on-chain payment \(attempt.txid ?? "") through \(attempt.releaseTxid ?? "another transaction")")
            return
        }
        try await mutationLock.withLock {
            guard try await attemptService.pendingAttempt(context: context) == attempt else { throw OnchainSendAttemptError.unresolved }
            let proofs = try await loadProofs()
            let remaining = proofs.filter { proof in
                !(PubkyPublicKeyFormat.matches(proof.identity, payer) && proof.requestId == requestId && proof.kind == .onchain &&
                    !proof.hasUnsupportedOnchainWallet && proof.proofData == nil && proof.onchainAcceptanceVerified != true &&
                    (proof.onchainWalletId == nil || proof.onchainWalletId == WalletScope.default) &&
                    (proof.paymentIdentifier == nil || attempt.containsCandidate(proof.paymentIdentifier)))
            }
            if remaining != proofs {
                try await persist(remaining)
            }
            do {
                try await attemptService.closeUnpayable(attempt)
            } catch {
                if remaining != proofs {
                    try? await persist(proofs)
                }
                throw error
            }
        }
        Self.proofStateChangedSubject.send()
        logInfo("Released on-chain payment \(attempt.txid ?? "") through \(attempt.releaseTxid ?? "") after its request ended")
    }

    func resolvedOnchainPayment(requestId: PaykitPaymentRequest.ID, identity: String,
                                context: OnchainSendPendingContext?,
                                priority: PaykitSdkOperationLock.Priority = .ordered) async -> PaykitOnchainPaymentResolution?
    {
        do {
            try await requireRecoveryPayer(identity)
            let proof = try await pendingOnchainPayment(requestId: requestId, identity: identity)
            let attempt: OnchainSendAttempt? = if let context {
                try await attemptService.pendingAttempt(context: context)
            } else {
                nil
            }
            let txid: String?
            var completionPriority: PaykitSdkOperationLock.Priority = .ordered
            if let attempt, attempt.requestId == requestId, attempt.status == .accepted,
               PubkyPublicKeyFormat.matches(attempt.recoveryContext?.paymentIdentity ?? identity, identity)
            {
                txid = attempt.txid
                if attempt.walletId == OnchainSendAttemptService.walletId(index: 0),
                   let proof, !proof.hasUnsupportedOnchainWallet,
                   PubkyPublicKeyFormat.matches(attempt.recoveryContext?.paymentIdentity, identity)
                {
                    completionPriority = priority
                }
            } else if let proof, !proof.hasUnsupportedOnchainWallet, proof.onchainAcceptanceVerified == true,
                      proof.paymentIdentifier == proof.proofData
            {
                txid = proof.paymentIdentifier
            } else {
                return nil
            }
            guard let txid, await completeOnchainPayment(
                requestId: requestId, identity: identity, txid: txid, priority: completionPriority
            ) else { return nil }
            return PaykitOnchainPaymentResolution(identity: identity, requestId: requestId, transactionId: txid)
        } catch { return nil }
    }

    func requireRecoveryPayer(_ payer: String) async throws {
        guard try await PubkyPublicKeyFormat.matches(currentIdentity(), payer) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
    }

    func markOnchainPaymentStarted(
        _ request: PaykitPaymentRequest,
        address: String,
        hardwareWalletId: String? = nil,
        paymentIdentity: String? = nil,
        signedTx: HwFundingSignedTx? = nil,
        privatePaymentListVersion: UInt64? = nil,
        previousPrivatePaymentListVersion: UInt64? = nil,
        sparkWithdrawal: Bool = false
    ) async throws {
        let identity = try await currentIdentity()
        try await mutationLock.withLock {
            try await markOnchainPaymentStartedLocked(
                request,
                address: address,
                hardwareWalletId: hardwareWalletId,
                paymentIdentity: paymentIdentity,
                identity: identity,
                serializedTx: signedTx?.serializedTx,
                signedTx: signedTx,
                privatePaymentListVersion: privatePaymentListVersion,
                previousPrivatePaymentListVersion: previousPrivatePaymentListVersion,
                sparkWithdrawal: sparkWithdrawal
            )
        }
    }

    private func markOnchainPaymentStartedLocked(
        _ request: PaykitPaymentRequest,
        address: String,
        hardwareWalletId: String?,
        paymentIdentity: String?,
        identity: String,
        serializedTx: String?,
        signedTx: HwFundingSignedTx?,
        privatePaymentListVersion: UInt64?,
        previousPrivatePaymentListVersion: UInt64?,
        sparkWithdrawal: Bool = false
    ) async throws {
        if let hardwareWalletId {
            guard hardwareWalletId != WalletScope.default, hardwareTransactionLookup.hasWallet(walletId: hardwareWalletId)
            else { throw PaykitPaymentRequestError.requestUnavailable }
        }
        if hardwareWalletId != nil || paymentIdentity != nil {
            guard PubkyPublicKeyFormat.matches(identity, paymentIdentity) else { throw PaykitPaymentRequestError.requestUnavailable }
        }
        if let signedTx {
            guard signedTx.feeRate.isFinite, signedTx.feeRate >= 0,
                  UInt64(exactly: signedTx.feeRate.rounded(.up)) != nil
            else { throw PaykitPaymentRequestError.requestUnavailable }
        }
        let signedTxid = try serializedTx.map { raw in
            guard hardwareWalletId != nil else { throw PaykitPaymentRequestError.requestUnavailable }
            return try SignedTransactionId.fromHex(raw)
        }
        var pendingProofs = try await loadProofs()
        guard let index = pendingProofs.lastIndex(where: {
            PubkyPublicKeyFormat.matches($0.identity, identity) &&
                $0.requestId == request.id &&
                $0.kind == .onchain &&
                !$0.hasUnsupportedOnchainWallet &&
                !$0.paymentStarted &&
                $0.paymentIdentifier == nil &&
                $0.proofData == nil
        }) else {
            throw PaykitPaymentRequestError.requestUnavailable
        }
        pendingProofs[index].paymentStarted = true
        pendingProofs[index].onchainAddress = address
        guard request.matchesOnchainPayment(pendingProofs[index]) else { throw PaykitPaymentRequestError.amountMismatch }
        pendingProofs[index].onchainWalletId = hardwareWalletId
        pendingProofs[index].paymentIdentifier = signedTxid
        pendingProofs[index].hardwareSignedTransaction = serializedTx
        pendingProofs[index].hardwareMiningFeeSats = signedTx?.miningFeeSats
        pendingProofs[index].hardwareFeeRate = signedTx.map { UInt64($0.feeRate.rounded(.up)) }
        pendingProofs[index].hardwareTotalSpent = signedTx?.totalSpent
        pendingProofs[index].hardwareDispatchAttempted = signedTx.map { _ in false }
        pendingProofs[index].privatePaymentListVersion = privatePaymentListVersion
        pendingProofs[index].previousPrivatePaymentListVersion = privatePaymentListVersion == nil ? nil : previousPrivatePaymentListVersion
        pendingProofs[index].sparkWithdrawal = sparkWithdrawal ? true : nil
        try await persist(pendingProofs)
    }

    func retainedHardwareOnchainPayment(
        requestId: PaykitPaymentRequest.ID, paymentIdentity: String, walletId: String,
        address: String, amountSats: UInt64,
        privatePaykitService: PrivatePaykitService = .shared
    ) async throws -> RetainedHardwareOnchainPayment? {
        let identity = try await currentIdentity()
        guard PubkyPublicKeyFormat.matches(identity, paymentIdentity), walletId != WalletScope.default,
              hardwareTransactionLookup.hasWallet(walletId: walletId)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        return try await mutationLock.withLock {
            guard try await PubkyPublicKeyFormat.matches(currentIdentity(), identity) else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            let proofs = try await loadProofs()
            guard let proof = proofs.first(where: {
                      PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                          $0.kind == .onchain && $0.paymentStarted && $0.onchainWalletId == walletId &&
                          $0.onchainAddress == address && $0.onchainAmountSats == amountSats &&
                          $0.proofData == nil && $0.onchainAcceptanceVerified != true
                  }), let raw = proof.hardwareSignedTransaction,
                  try SignedTransactionId.fromHex(raw) == proof.paymentIdentifier,
                  let fee = proof.hardwareMiningFeeSats, let rate = proof.hardwareFeeRate,
                  let spent = proof.hardwareTotalSpent
            else { return nil }
            if let version = proof.privatePaymentListVersion {
                try await privatePaykitService.retainOriginalPaymentListVersion(publicKey: proof.requestId.counterparty, version: version)
            }
            return RetainedHardwareOnchainPayment(
                signedTx: HwFundingSignedTx(serializedTx: raw, miningFeeSats: fee, feeRate: Float(rate), totalSpent: spent),
                hasAttemptedBroadcast: proof.hardwareDispatchAttempted != false,
                isRefusedForNavigation: proof.hardwareRefusedForNavigation == true
            )
        }
    }

    func retainHardwareOnchainCandidate(
        requestId: PaykitPaymentRequest.ID, paymentIdentity: String, walletId: String,
        address: String, amountSats: UInt64, serializedTx: String
    ) async throws {
        let txid = try SignedTransactionId.fromHex(serializedTx)
        let identity = try await currentIdentity()
        guard PubkyPublicKeyFormat.matches(identity, paymentIdentity), walletId != WalletScope.default,
              hardwareTransactionLookup.hasWallet(walletId: walletId)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        try await mutationLock.withLock {
            guard try await PubkyPublicKeyFormat.matches(currentIdentity(), identity) else { throw PaykitPaymentRequestError.requestUnavailable }
            var proofs = try await loadProofs()
            guard let index = proofs.lastIndex(where: {
                PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                    $0.kind == .onchain && $0.paymentStarted && $0.onchainWalletId == walletId &&
                    $0.onchainAddress == address && $0.onchainAmountSats == amountSats &&
                    $0.proofData == nil && $0.onchainAcceptanceVerified != true &&
                    ($0.paymentIdentifier == nil || $0.paymentIdentifier == txid) &&
                    ($0.hardwareSignedTransaction == nil || $0.hardwareSignedTransaction == serializedTx)
            }) else { throw PaykitPaymentRequestError.operationInProgress }
            proofs[index].paymentIdentifier = txid
            proofs[index].hardwareSignedTransaction = serializedTx
            proofs[index].hardwareDispatchAttempted = true
            try await persist(proofs)
        }
    }

    func markHardwareCandidateRefused(
        requestId: PaykitPaymentRequest.ID, paymentIdentity: String, walletId: String, serializedTx: String,
        refused: Bool
    ) async throws {
        let identity = try await currentIdentity()
        let txid = try SignedTransactionId.fromHex(serializedTx)
        guard PubkyPublicKeyFormat.matches(identity, paymentIdentity), walletId != WalletScope.default,
              hardwareTransactionLookup.hasWallet(walletId: walletId)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        try await mutationLock.withLock {
            guard try await PubkyPublicKeyFormat.matches(currentIdentity(), identity) else {
                throw PaykitPaymentRequestError.requestUnavailable
            }
            var proofs = try await loadProofs()
            guard let index = proofs.firstIndex(where: {
                PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                    $0.onchainWalletId == walletId && $0.kind == .onchain && $0.paymentStarted &&
                    $0.paymentIdentifier == txid && $0.hardwareSignedTransaction == serializedTx &&
                    $0.hardwareDispatchAttempted == true && $0.proofData == nil && $0.onchainAcceptanceVerified != true
            }) else { throw PaykitPaymentRequestError.operationInProgress }
            proofs[index].hardwareRefusedForNavigation = refused
            try await persist(proofs)
        }
    }

    /// Only the coordinator's definite first queued-dispatch expiry may remove this exact candidate.
    func clearHardwareCandidateBeforeDispatch(
        requestId: PaykitPaymentRequest.ID, paymentIdentity: String, walletId: String, serializedTx: String,
        privatePaykitService: PrivatePaykitService = .shared
    ) async -> Bool {
        guard let identity = PubkyPublicKeyFormat.normalized(paymentIdentity), walletId != WalletScope.default,
              let txid = try? SignedTransactionId.fromHex(serializedTx)
        else { return false }
        do {
            return try await mutationLock.withLock {
                let proofs = try await loadProofs()
                guard let original = proofs.first(where: {
                    PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                        $0.onchainWalletId == walletId && $0.kind == .onchain && $0.paymentStarted &&
                        $0.paymentIdentifier == txid && $0.hardwareSignedTransaction == serializedTx &&
                        $0.proofData == nil && $0.onchainAcceptanceVerified != true
                }) else { return false }
                if let version = original.privatePaymentListVersion {
                    try await privatePaykitService.releaseUnsentPaymentListVersion(
                        publicKey: original.requestId.counterparty,
                        version: version,
                        previousVersion: original.previousPrivatePaymentListVersion
                    )
                }
                do {
                    try await persist(proofs.filter { $0 != original })
                } catch {
                    if let version = original.privatePaymentListVersion {
                        try await privatePaykitService.retainOriginalPaymentListVersion(publicKey: original.requestId.counterparty, version: version)
                    }
                    throw error
                }
                return true
            }
        } catch { return false }
    }

    @discardableResult
    func completeHardwareOnchainPayment(_ request: PaykitPaymentRequest, paymentIdentity: String, walletId: String, txid: String) async -> Bool {
        guard let identity = PubkyPublicKeyFormat.normalized(paymentIdentity) else { return false }
        return await completeHardwareOnchainPayment(requestId: request.id, identity: identity, walletId: walletId, txid: txid)
    }

    private func completeHardwareOnchainPayment(
        requestId: PaykitPaymentRequest.ID,
        identity: String,
        walletId: String,
        txid: String,
        deliverInBackground: Bool = true
    ) async -> Bool {
        guard walletId != WalletScope.default, Self.isHex(txid, byteCount: 32) else { return false }
        let key = HardwareCompletionKey(identity: identity, requestId: requestId, walletId: walletId)
        guard hardwareCompletionsInProgress.insert(key).inserted else { return false }
        defer { hardwareCompletionsInProgress.remove(key) }
        do {
            let original: PendingPaykitPaymentProof? = try await mutationLock.withLock {
                var proofs = try await loadProofs()
                guard let index = proofs.lastIndex(where: {
                    PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                        $0.kind == .onchain && $0.paymentStarted && $0.onchainWalletId == walletId &&
                        ($0.paymentIdentifier == nil || $0.paymentIdentifier?.caseInsensitiveCompare(txid) == .orderedSame) &&
                        ($0.proofData == nil || $0.proofData?.caseInsensitiveCompare(txid) == .orderedSame)
                }) else { return nil }
                if proofs[index].paymentIdentifier == nil {
                    proofs[index].paymentIdentifier = txid.lowercased()
                    try await persist(proofs)
                }
                return proofs[index]
            }
            guard let original else { return false }
            var detail: TransactionDetail?
            var completed = original
            var didCompleteLocalFollowup = false
            if original.onchainAcceptanceVerified != true || original.proofData == nil {
                let observed = try await hardwareTransactionLookup.transactionDetail(walletId: walletId, txid: txid)
                guard observed.txid.caseInsensitiveCompare(txid) == .orderedSame, observed.sent > 0 else { return false }
                detail = observed
                let saved: PendingPaykitPaymentProof? = try await mutationLock.withLock {
                    var proofs = try await loadProofs()
                    guard let index = proofs.firstIndex(of: original) else { return nil }
                    proofs[index].proofData = txid.lowercased()
                    proofs[index].onchainAcceptanceVerified = true
                    try await persist(proofs)
                    return proofs[index]
                }
                guard let saved else { return false }
                completed = saved
            }
            if completed.onchainLocalFollowupComplete != true {
                try await hardwareFollowup(completed, detail)
                let followedUp: PendingPaykitPaymentProof? = try await mutationLock.withLock {
                    var proofs = try await loadProofs()
                    if let index = proofs.firstIndex(of: completed) {
                        proofs[index].onchainLocalFollowupComplete = true
                        proofs[index].onchainResolutionAwaitingConsumption = true
                        try await persist(proofs)
                        return proofs[index]
                    }
                    return nil
                }
                guard let followedUp else { return false }
                completed = followedUp
                didCompleteLocalFollowup = true
            }
            if didCompleteLocalFollowup || completed.onchainResolutionAwaitingConsumption == true {
                let resolution = PaykitOnchainPaymentResolution(
                    identity: completed.identity, requestId: requestId, transactionId: txid.lowercased(), walletId: walletId
                )
                if didCompleteLocalFollowup || Self.onchainPaymentResolutionSubject.value != resolution {
                    Self.onchainPaymentResolutionSubject.send(resolution)
                }
            }
            if deliverInBackground {
                submitInBackground(completed)
            } else {
                _ = await submit(completed, onlyIfRetained: true)
            }
            return true
        } catch {
            logWarning("Hardware Paykit payment remains pending exact transaction/local follow-up: \(error)")
            return false
        }
    }

    nonisolated static func restoreHardwareActivity(_ proof: PendingPaykitPaymentProof, detail: TransactionDetail?) async throws {
        guard proof.onchainAcceptanceVerified == true, let walletId = proof.onchainWalletId, walletId != WalletScope.default,
              let txid = proof.paymentIdentifier, proof.proofData?.caseInsensitiveCompare(txid) == .orderedSame,
              let address = proof.onchainAddress, let amount = proof.onchainAmountSats
        else { throw PaykitPaymentRequestError.requestUnavailable }
        let metadata = try await ServiceQueue.background(.core) {
            try BitkitCore.getPreActivityMetadata(walletId: walletId, searchKey: txid, searchByAddress: false)
        }
        let existing = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid, walletId: walletId)
        var observed = detail
        if existing == nil, observed == nil {
            observed = try await PaykitHardwareTransactionLookup().transactionDetail(walletId: walletId, txid: txid)
            guard observed?.txid.caseInsensitiveCompare(txid) == .orderedSame, (observed?.sent ?? 0) > 0
            else { throw OnchainSendAttemptError.localFollowupNotSaved }
        }
        guard let fee = observed?.fee ?? existing?.fee else { throw OnchainSendAttemptError.localFollowupNotSaved }
        let feeRate = metadata?.feeRate ?? existing?.feeRate ?? UInt64(observed?.feeRate ?? 0)
        guard await CoreService.shared.activity.createSentOnchainActivityFromSendResult(
            txid: txid, address: address, amount: amount, fee: fee, feeRate: UInt32(clamping: feeRate),
            // A saved Sent row may already have a later user contact edit, including deletion.
            // Preserve it even if the proof acknowledgement write needs to be retried.
            contact: existing?.txType == .sent ? existing?.contact : proof.requestId.counterparty, walletId: walletId
        ) else { throw OnchainSendAttemptError.localFollowupNotSaved }
        if let tags = metadata?.tags, !tags.isEmpty {
            try await CoreService.shared.activity.appendTags(toActivity: txid, tags, walletId: walletId)
        }
        guard let saved = try await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid, walletId: walletId),
              saved.txType == .sent, saved.txId.caseInsensitiveCompare(txid) == .orderedSame
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
    }

    func resolvedHardwarePayment(requestId: PaykitPaymentRequest.ID, identity: String, walletId: String,
                                 txid: String) async -> PaykitOnchainPaymentResolution?
    {
        guard let active = try? await currentIdentity(), PubkyPublicKeyFormat.matches(active, identity) else { return nil }
        let pending: PendingPaykitPaymentProof?
        do { pending = try await pendingOnchainPayment(requestId: requestId, identity: identity) }
        catch { return nil }
        if let proof = pending,
           proof.onchainWalletId == walletId, proof.onchainAcceptanceVerified == true,
           proof.paymentIdentifier?.caseInsensitiveCompare(txid) == .orderedSame,
           proof.proofData?.caseInsensitiveCompare(txid) == .orderedSame
        {
            guard await completeHardwareOnchainPayment(requestId: requestId, identity: identity, walletId: walletId, txid: txid) else { return nil }
        } else {
            // Delivery can remove the local proof before Pending reopens. Require both
            // exact remote proof and fresh original-wallet observation, never a local row alone.
            guard hardwareTransactionLookup.hasWallet(walletId: walletId),
                  let records = try? await sdk.paymentRequests(), records.contains(where: { Self.hasExactOnchainProof(
                      requestId: requestId,
                      txid: txid,
                      in: $0
                  ) }),
                  let detail = try? await hardwareTransactionLookup.transactionDetail(walletId: walletId, txid: txid),
                  detail.txid.caseInsensitiveCompare(txid) == .orderedSame, detail.sent > 0,
                  let activity = try? await CoreService.shared.activity.getOnchainActivityByTxId(txid: txid, walletId: walletId),
                  activity.txType == .sent
            else { return nil }
        }
        return PaykitOnchainPaymentResolution(identity: identity, requestId: requestId, transactionId: txid.lowercased(), walletId: walletId)
    }

    func completeLightningPayment(
        paymentHash: String, preimage: String?, priority: PaykitSdkOperationLock.Priority = .ordered
    ) async {
        guard let preimage,
              Self.preimage(preimage, matchesPaymentHash: paymentHash)
        else {
            if preimage != nil {
                logWarning("Ignored a Paykit Lightning proof whose preimage did not match its payment hash")
            }
            return
        }

        do {
            let (completed, persisted) = try await mutationLock.withLock {
                var proofs = try await loadProofs()
                let indexes = proofs.indices
                    .filter { proofs[$0].kind == .lightning && proofs[$0].paymentIdentifier?.caseInsensitiveCompare(paymentHash) == .orderedSame }
                for index in indexes {
                    proofs[index].proofData = preimage.lowercased()
                }
                let completed = indexes.map { proofs[$0] }
                if !completed.isEmpty {
                    do { try await persist(proofs) }
                    catch {
                        logWarning("Failed to persist completed Lightning proof; attempting immediate delivery: \(error)")
                        return (completed, false)
                    }
                }
                return (completed, true)
            }
            for proof in completed {
                if persisted {
                    submitInBackground(proof, priority: priority)
                    continue
                }
                guard await !submit(proof) else { continue }
                try await mutationLock.withLock {
                    var proofs = try await loadProofs()
                    guard let index = proofs.firstIndex(where: {
                        PubkyPublicKeyFormat.matches($0.identity, proof.identity) && $0.requestId == proof.requestId &&
                            $0.kind == .lightning && $0.paymentIdentifier == proof.paymentIdentifier
                    }) else { return }
                    proofs[index].proofData = proof.proofData
                    try await persist(proofs)
                }
            }
        } catch { logWarning("Failed to complete a Paykit Lightning payment proof: \(error)") }
    }

    @discardableResult
    func completeOnchainPayment(
        _ request: PaykitPaymentRequest,
        txid: String,
        paymentAppId: String,
        paymentEndpointIdentifier: String
    ) async -> Bool {
        guard let identity = try? await currentIdentity() else { return false }
        return await completeOnchainPayment(
            requestId: request.id,
            identity: identity,
            txid: txid,
            priority: .interactive
        )
    }

    private func completeOnchainPayment(
        requestId: PaykitPaymentRequest.ID,
        identity: String,
        txid: String,
        priority: PaykitSdkOperationLock.Priority = .ordered
    ) async -> Bool {
        guard Self.isHex(txid, byteCount: 32) else { return false }
        do {
            // SDK operations can suspend on network. Obtain remote evidence before the
            // storage critical section, then re-read all mutable proof/attempt state there.
            let snapshot = try await loadProofs()
            let hasStartedProof = snapshot.contains {
                PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                    $0.kind == .onchain && !$0.hasUnsupportedOnchainWallet && $0.paymentStarted
            }
            let hasRemoteProof = hasStartedProof ? false : try await sdk.paymentRequests().contains(where: {
                Self.hasExactOnchainProof(requestId: requestId, txid: txid, in: $0)
            })
            let result: (Bool, PendingPaykitPaymentProof?) = try await mutationLock.withLock {
                var proofs = try await loadProofs()
                if let completed = proofs.last(where: {
                    PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                        $0.kind == .onchain && !$0.hasUnsupportedOnchainWallet && $0.onchainAcceptanceVerified == true &&
                        $0.paymentStarted && $0.paymentIdentifier?.caseInsensitiveCompare(txid) == .orderedSame &&
                        $0.proofData?.caseInsensitiveCompare(txid) == .orderedSame
                }) {
                    return (true, completed)
                }
                guard let accepted = try await attemptService.acceptedRequestContext(requestId: requestId, paymentIdentity: identity),
                      accepted.txid?.caseInsensitiveCompare(txid) == .orderedSame
                else { return (false, nil) }
                guard let index = proofs.lastIndex(where: {
                    guard PubkyPublicKeyFormat.matches($0.identity, identity), $0.requestId == requestId,
                          $0.kind == .onchain, !$0.hasUnsupportedOnchainWallet, $0.paymentStarted
                    else { return false }
                    if accepted.recoveryContext != nil {
                        // Only this original operation can associate its pending candidate with the winner.
                        // Never overwrite a proof already verified/submitted for another candidate.
                        guard $0.onchainAddress == accepted.address, $0.onchainAmountSats == accepted.amountSats,
                              $0.onchainAcceptanceVerified != true
                        else { return false }
                        return ($0.paymentIdentifier == nil && $0.proofData == nil) ||
                            ($0.proofData == nil && accepted.containsCandidate($0.paymentIdentifier)) ||
                            ($0.paymentIdentifier?.caseInsensitiveCompare(txid) == .orderedSame &&
                                $0.proofData?.caseInsensitiveCompare(txid) == .orderedSame)
                    }
                    return ($0.paymentIdentifier == nil && $0.proofData == nil) ||
                        ($0.paymentIdentifier?.caseInsensitiveCompare(txid) == .orderedSame &&
                            $0.proofData?.caseInsensitiveCompare(txid) == .orderedSame)
                }) else { return (hasRemoteProof, nil) }
                proofs[index].paymentIdentifier = txid.lowercased()
                proofs[index].proofData = txid.lowercased()
                proofs[index].onchainAcceptanceVerified = true
                try await persist(proofs)
                return (true, proofs[index])
            }
            guard result.0 else { return false }
            if let completed = result.1 {
                submitInBackground(completed, priority: priority)
            }
            guard await resumeAcceptedRequestFollowup(requestId: requestId, txid: txid) else { return false }
            if let completed = result.1 {
                Self.onchainPaymentResolutionSubject.send(PaykitOnchainPaymentResolution(
                    identity: completed.identity, requestId: requestId, transactionId: txid.lowercased()
                ))
            }
            return true
        } catch {
            logWarning("Failed to retain a completed Paykit on-chain proof for retry: \(error)")
            return false
        }
    }

    /// Returns false when the proofs could not be saved without it.
    @discardableResult
    func failLightningPayment(paymentHash: String) async -> Bool {
        await removeProofs {
            $0.kind == .lightning && $0.paymentIdentifier?.caseInsensitiveCompare(paymentHash) == .orderedSame
        }
    }

    /// Removes only `requestId`'s proof for `paymentHash`, so another request paying the same invoice keeps its own.
    /// Returns false when the proofs could not be saved without it.
    func failLightningPayment(paymentHash: String, requestId: PaykitPaymentRequest.ID, identity: String) async -> Bool {
        await removeProofs {
            $0.kind == .lightning && $0.requestId == requestId && PubkyPublicKeyFormat.matches($0.identity, identity) &&
                $0.paymentIdentifier?.caseInsensitiveCompare(paymentHash) == .orderedSame
        }
    }

    func failLightningPayment(paymentHash: String, submissionError: Error) async -> Bool {
        guard Self.submissionSentNothing(submissionError) else { return false }
        await failLightningPayment(paymentHash: paymentHash)
        return true
    }

    /// Whether the submission error proves nothing reached the node.
    static func submissionSentNothing(_ submissionError: Error) -> Bool {
        let underlyingError = (submissionError as? AppError)?.underlyingError ?? submissionError
        if underlyingError as? PaykitPaymentRequestError == .requestExpired {
            // The local deadline gate runs before submitting to the node.
        } else if underlyingError as? PaykitPaymentRequestError == .requestUnavailable {
            // The authorization recheck before submission refused it, for instance for a contact blocked meanwhile.
        } else if underlyingError is ChannelFreeRailSendRefused {
            // Spark refused it before sending: not connected, not preparable, or over the fee limit.
        } else if let serviceError = underlyingError as? CustomServiceError {
            guard serviceError == .nodeNotSetup || serviceError == .nodeNotStarted else { return false }
        } else if let nodeError = underlyingError as? NodeError {
            switch nodeError {
            case .NotRunning, .InvalidInvoice, .InvalidAmount, .PaymentSendingFailed:
                break
            default:
                return false
            }
        } else {
            return false
        }
        return true
    }

    /// Completes the on-chain proof of a request Spark paid by withdrawing to the payee's address. Spark's withdrawal
    /// isn't one of the node's send attempts, so its txid is the proof as soon as Spark returns it.
    func completeSparkOnchainPayment(requestId: PaykitPaymentRequest.ID, identity: String, txid: String) async -> Bool {
        guard Self.isHex(txid, byteCount: 32) else { return false }
        do {
            let completed: PendingPaykitPaymentProof? = try await mutationLock.withLock {
                var proofs = try await loadProofs()
                guard let index = proofs.lastIndex(where: {
                    PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId && $0.kind == .onchain &&
                        $0.paymentStarted && $0.onchainWalletId == nil && $0.sparkWithdrawal == true &&
                        ($0.paymentIdentifier == nil || $0.paymentIdentifier?.caseInsensitiveCompare(txid) == .orderedSame)
                }) else { return nil }
                proofs[index].paymentIdentifier = txid.lowercased()
                proofs[index].proofData = txid.lowercased()
                proofs[index].onchainAcceptanceVerified = true
                proofs[index].onchainLocalFollowupComplete = true
                try await persist(proofs)
                return proofs[index]
            }
            // No started proof left means an earlier pass already saved it, or the request no longer waits on one.
            if let completed {
                submitInBackground(completed, priority: .interactive)
            }
            return true
        } catch {
            logWarning("Failed to retain a Spark on-chain proof for retry: \(error)")
            return false
        }
    }

    /// Drops the started on-chain proof of a request whose Spark withdrawal never went out, giving back the private list
    /// version it consumed when the contact's list is still at exactly that version. Only a proof the withdrawal started
    /// goes, never a direct on-chain send's for the same request. `.failed` when it could not be dropped, so the
    /// withdrawal's journal stays open for a retry.
    @discardableResult
    func failSparkOnchainPayment(
        requestId: PaykitPaymentRequest.ID,
        identity: String,
        unstartedPaymentList: SparkContactWithdrawal.PaymentList? = nil,
        privatePaykitService: PrivatePaykitService = .shared,
        settleAllowance: () async -> Bool = { true }
    ) async -> SparkProofRelease {
        do {
            return try await mutationLock.withLock {
                let proofs = try await loadProofs()
                let unsent = proofs.filter {
                    PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId && $0.kind == .onchain &&
                        $0.paymentStarted && $0.onchainWalletId == nil && $0.sparkWithdrawal == true &&
                        $0.paymentIdentifier == nil && $0.proofData == nil
                }
                guard !unsent.isEmpty else {
                    // A kill before the proof started leaves the list the request consumed only in the journal.
                    if let list = unstartedPaymentList {
                        try await privatePaykitService.releaseUnsentPaymentListVersion(
                            publicKey: requestId.counterparty,
                            version: list.version,
                            previousVersion: list.previousVersion
                        )
                    }
                    return .nothingStarted
                }
                // The allowance attempt is settled before the proof goes: a restart in between, or a failed ledger
                // write, leaves the proof and so the journal, which retry the settlement.
                guard await settleAllowance() else { return .failed }
                for proof in unsent {
                    guard let version = proof.privatePaymentListVersion else { continue }
                    try await privatePaykitService.releaseUnsentPaymentListVersion(
                        publicKey: proof.requestId.counterparty,
                        version: version,
                        previousVersion: proof.previousPrivatePaymentListVersion
                    )
                }
                do {
                    try await persist(proofs.filter { !unsent.contains($0) })
                } catch {
                    for proof in unsent {
                        guard let version = proof.privatePaymentListVersion else { continue }
                        try await privatePaykitService.retainOriginalPaymentListVersion(publicKey: proof.requestId.counterparty, version: version)
                    }
                    throw error
                }
                return .released
            }
        } catch {
            logWarning("Failed to clear an unsent Spark on-chain proof: \(error)")
            return .failed
        }
    }

    @discardableResult
    func failOnchainPayment(_ request: PaykitPaymentRequest, paymentIdentity: String? = nil) async -> Bool {
        let liveIdentity = paymentIdentity == nil ? try? await currentIdentity() : nil
        return await mutationLock.withLock {
            do {
                let pendingProofs = try await loadProofs()
                let candidates = pendingProofs.filter {
                    $0.requestId == request.id && $0.kind == .onchain && !$0.hasUnsupportedOnchainWallet &&
                        $0.paymentStarted && $0.paymentIdentifier == nil && $0.proofData == nil
                }
                guard !candidates.isEmpty else { return true }
                let candidateIdentities = Set(candidates.compactMap { PubkyPublicKeyFormat.normalized($0.identity) })
                guard let targetIdentity = paymentIdentity ?? liveIdentity ??
                    (candidateIdentities.count == 1 ? candidateIdentities.first : nil)
                else { return false }
                let remainingProofs = pendingProofs.filter { proof in
                    !(candidates.contains(proof) && PubkyPublicKeyFormat.matches(proof.identity, targetIdentity))
                }
                if remainingProofs != pendingProofs {
                    try await persist(remainingProofs)
                }
                return true
            } catch {
                logWarning("Failed to roll back an undispatched Paykit payment proof: \(error)")
                return false
            }
        }
    }

    func cancelHardwarePaymentBeforeDispatch(
        _ request: PaykitPaymentRequest, paymentIdentity: String, walletId: String,
        privatePaykitService: PrivatePaykitService = .shared
    ) async {
        guard let identity = PubkyPublicKeyFormat.normalized(paymentIdentity), walletId != WalletScope.default,
              hardwareTransactionLookup.hasWallet(walletId: walletId) else { return }
        do {
            try await mutationLock.withLock {
                let proofs = try await loadProofs()
                guard let original = proofs.first(where: {
                    PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == request.id &&
                        $0.kind == .onchain && $0.onchainWalletId == walletId && $0.paymentStarted &&
                        ($0.paymentIdentifier == nil ||
                            ($0.hardwareDispatchAttempted == false && $0.paymentIdentifier != nil &&
                                $0.hardwareSignedTransaction.flatMap { try? SignedTransactionId.fromHex($0) } == $0.paymentIdentifier)) &&
                        $0.proofData == nil && $0.onchainAcceptanceVerified != true
                }) else { return }
                // Only an exact, definitely unsent receipt authorizes releasing its consumed version.
                if let version = original.privatePaymentListVersion {
                    try await privatePaykitService.releaseUnsentPaymentListVersion(
                        publicKey: request.counterparty,
                        version: version,
                        previousVersion: original.previousPrivatePaymentListVersion
                    )
                }
                do {
                    try await persist(proofs.filter { $0 != original })
                } catch {
                    if let version = original.privatePaymentListVersion {
                        try await privatePaykitService.retainOriginalPaymentListVersion(publicKey: original.requestId.counterparty, version: version)
                    }
                    throw error
                }
            }
        } catch {
            logWarning("Failed to clear definitely unsent hardware payment: \(error)")
        }
    }

    func cancelPreparation(_ request: PaykitPaymentRequest) async {
        await removeRequestProofs(request) {
            !$0.hasUnsupportedOnchainWallet &&
                !$0.paymentStarted &&
                $0.paymentIdentifier == nil &&
                $0.proofData == nil
        }
    }

    func reconcile() async {
        do {
            var pendingProofs = try await loadProofs()
            let acceptedRequest = try await attemptService.acceptedRequestAttempt()
            guard !pendingProofs.isEmpty || acceptedRequest != nil, let identityStatus = try await sdk.identityStatus(),
                  identityStatus.capability == .privateLinkCapable,
                  let publicKey = identityStatus.publicKey,
                  let identity = PubkyPublicKeyFormat.normalized(publicKey)
            else { return }

            if let acceptedRequest, let requestId = acceptedRequest.requestId, let txid = acceptedRequest.txid,
               acceptedRequest.recoveryContext?.paymentIdentity == nil ||
               PubkyPublicKeyFormat.matches(acceptedRequest.recoveryContext?.paymentIdentity, identity)
            {
                let hasSavedProof = pendingProofs.contains {
                    PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId &&
                        $0.kind == .onchain && !$0.hasUnsupportedOnchainWallet && $0.onchainAcceptanceVerified == true &&
                        $0.paymentStarted && $0.paymentIdentifier?.caseInsensitiveCompare(txid) == .orderedSame &&
                        $0.proofData?.caseInsensitiveCompare(txid) == .orderedSame
                }
                var hasDurableProof = hasSavedProof
                if !hasDurableProof {
                    hasDurableProof = try await sdk.paymentRequests().contains(where: {
                        Self.hasExactOnchainProof(requestId: requestId, txid: txid, in: $0)
                    })
                }
                if hasDurableProof, await resumeAcceptedRequestFollowup(requestId: requestId, txid: txid, onlyIfIncomplete: true) {
                    Self.onchainPaymentResolutionSubject.send(PaykitOnchainPaymentResolution(
                        identity: identity, requestId: requestId, transactionId: txid.lowercased()
                    ))
                }
            }
            pendingProofs = await removingSettledUnsupportedWalletProofs(from: pendingProofs, identity: identity)
            let identityProofs = pendingProofs.filter {
                PubkyPublicKeyFormat.matches($0.identity, identity)
            }
            for proof in identityProofs {
                do {
                    if proof.kind == .onchain, proof.paymentStarted,
                       let walletId = proof.onchainWalletId, walletId != WalletScope.default,
                       let txid = proof.paymentIdentifier
                    {
                        guard hardwareTransactionLookup.hasWallet(walletId: walletId) else { continue }
                        _ = await completeHardwareOnchainPayment(
                            requestId: proof.requestId, identity: proof.identity, walletId: walletId, txid: txid,
                            deliverInBackground: false
                        )
                        continue
                    }
                    guard !proof.hasUnsupportedOnchainWallet else { continue }
                    if proof.proofData != nil {
                        if proof.kind == .onchain, proof.onchainAcceptanceVerified != true {
                            if proof.paymentStarted,
                               let txid = try await attemptService.acceptedTransactionId(for: proof.requestId, paymentIdentity: identity),
                               proof.paymentIdentifier?.caseInsensitiveCompare(txid) == .orderedSame,
                               proof.proofData?.caseInsensitiveCompare(txid) == .orderedSame
                            {
                                _ = await completeOnchainPayment(requestId: proof.requestId, identity: proof.identity, txid: txid)
                            }
                            continue
                        }
                        await submit(proof, onlyIfRetained: proof.kind != .usdt)
                        continue
                    }
                    if proof.kind == .onchain,
                       proof.paymentStarted,
                       let txid = try await attemptService.acceptedTransactionId(for: proof.requestId, paymentIdentity: identity)
                    {
                        _ = await completeOnchainPayment(requestId: proof.requestId, identity: proof.identity, txid: txid)
                        continue
                    }
                    guard proof.kind == PaykitPaymentProofKind.lightning, let paymentHash = proof.paymentIdentifier else { continue }
                    switch await lightningPaymentLookup.status(paymentHash: paymentHash) {
                    case .pending, .unknown, .unavailable:
                        continue
                    case .failed:
                        await failLightningPayment(paymentHash: paymentHash)
                    case let .succeeded(preimage):
                        await completeLightningPayment(paymentHash: paymentHash, preimage: preimage)
                    }
                } catch {
                    logWarning("Failed to reconcile a pending Paykit payment proof: \(error)")
                }
            }
        } catch {
            logWarning("Failed to reconcile pending Paykit payment proofs: \(error)")
        }
    }

    private func resumeAcceptedRequestFollowup(requestId: PaykitPaymentRequest.ID, txid: String,
                                               onlyIfIncomplete: Bool = false) async -> Bool
    {
        do {
            return try await attemptService.resumeAcceptedRequestSend(requestId: requestId, txid: txid, onlyIfIncomplete: onlyIfIncomplete)
        } catch {
            logWarning("Accepted Paykit payment local follow-up remains guarded: \(error)")
            return false
        }
    }

    private static func hasExactOnchainProof(requestId: PaykitPaymentRequest.ID, txid: String, in record: Paykit.PaymentRequestRecord) -> Bool {
        record.localRole == .payer && record.paymentRequestId == requestId.paymentRequestId &&
            PubkyPublicKeyFormat.matches(record.counterparty, requestId.counterparty) &&
            record.paymentProofs.contains { proof in
                proof.billingPeriod.flatMap(PaykitBillingPeriod.init)?.startsAt == requestId.billingPeriodStartsAt &&
                    Self.proofValues(proof.proof.exportText()) == [
                        "type": PaykitPaymentProofKind.onchain.rawValue,
                        "data": txid.lowercased(),
                    ]
            }
    }

    private func removingSettledUnsupportedWalletProofs(
        from pendingProofs: [PendingPaykitPaymentProof],
        identity: String
    ) async -> [PendingPaykitPaymentProof] {
        let candidates = pendingProofs.filter {
            $0.hasUnsupportedOnchainWallet && PubkyPublicKeyFormat.matches($0.identity, identity) &&
                $0.onchainWalletId.map { hardwareTransactionLookup.hasWallet(walletId: $0) } != true
        }
        guard !candidates.isEmpty else { return pendingProofs }

        do {
            let records = try await sdk.paymentRequests()
            guard let identityStatus = try await sdk.identityStatus(),
                  identityStatus.capability == .privateLinkCapable,
                  PubkyPublicKeyFormat.matches(identityStatus.publicKey, identity)
            else { return pendingProofs }

            return try await mutationLock.withLock {
                let currentProofs = try await loadProofs()
                let remainingProofs = currentProofs.filter { proof in
                    !candidates.contains(proof) || !Self.hasSubmittedRemoteProof(matching: proof, in: records)
                }
                if remainingProofs != currentProofs {
                    try await persist(remainingProofs)
                }
                return remainingProofs
            }
        } catch {
            logWarning("Failed to reconcile Paykit payment proofs for another wallet: \(error)")
            return await (try? loadProofs()) ?? pendingProofs
        }
    }

    private static func hasSubmittedRemoteProof(
        matching pendingProof: PendingPaykitPaymentProof,
        in records: [Paykit.PaymentRequestRecord]
    ) -> Bool {
        records.contains { record in
            guard record.localRole == .payer,
                  record.paymentRequestId == pendingProof.requestId.paymentRequestId,
                  PubkyPublicKeyFormat.matches(record.counterparty, pendingProof.requestId.counterparty),
                  pendingProof.billingPeriod != nil || record.state == .proofSubmitted
            else { return false }

            return record.paymentProofs.contains { remoteProof in
                let billingPeriodMatches = if let billingPeriod = pendingProof.billingPeriod {
                    remoteProof.billingPeriod.flatMap(PaykitBillingPeriod.init) == billingPeriod
                } else {
                    remoteProof.billingPeriod == nil
                }
                guard billingPeriodMatches,
                      remoteProof.paymentEndpointIdentifier == pendingProof.paymentEndpointIdentifier,
                      let values = proofValues(remoteProof.proof.exportText()),
                      values["type"] == PaykitPaymentProofKind.onchain.rawValue,
                      let transactionId = values["data"],
                      isHex(transactionId, byteCount: 32)
                else { return false }

                return [pendingProof.paymentIdentifier, pendingProof.proofData]
                    .compactMap { $0 }
                    .allSatisfy { $0.caseInsensitiveCompare(transactionId) == .orderedSame }
            }
        }
    }

    func completedRequestProofKindsAwaitingSubmission(identity: String) async -> [PaykitPaymentRequest.ID: PaykitPaymentProofKind] {
        do {
            return try await loadProofs().reduce(into: [:]) { result, proof in
                guard PubkyPublicKeyFormat.matches(proof.identity, identity), proof.proofData != nil,
                      proof.kind != .onchain || proof.onchainAcceptanceVerified == true
                else { return }
                result[proof.requestId] = proof.kind
            }
        } catch {
            logWarning("Failed to inspect pending Paykit payment proofs: \(error)")
            return [:]
        }
    }

    func inFlightRequestIds(identity: String) async -> Set<PaykitPaymentRequest.ID> {
        do {
            return try await Set(loadProofs().compactMap { proof in
                guard PubkyPublicKeyFormat.matches(proof.identity, identity), proof.paymentStarted else { return nil }
                return proof.requestId
            })
        } catch {
            logWarning("Failed to inspect in-flight Paykit payment proofs: \(error)")
            return []
        }
    }

    func retainedHardwarePaymentForRetry(request: PaykitPaymentRequest) async throws -> PendingPaykitPaymentProof? {
        let proofs = try await loadProofs()
        try Task.checkCancellation()
        guard proofs.contains(where: { $0.requestId == request.id && $0.hardwareSignedTransaction != nil }) else { return nil }
        let identity = try await currentIdentity()
        let proof = await retainedHardwarePaymentsForRetry(identity: identity)[request.id]
        guard let proof, request.matchesOnchainPayment(proof), proof.billingPeriod == request.billingPeriod,
              request.acceptedPaymentEndpointIdentifiers.contains(proof.paymentEndpointIdentifier)
        else { return nil }
        return proof
    }

    /// Presentation-only access to the original refused hardware payment; in-flight guards stay intact.
    func retainedHardwarePaymentsForRetry(identity: String) async -> [PaykitPaymentRequest.ID: PendingPaykitPaymentProof] {
        do {
            var result: [PaykitPaymentRequest.ID: PendingPaykitPaymentProof] = [:]
            for proof in try await loadProofs() {
                guard PubkyPublicKeyFormat.matches(proof.identity, identity), proof.retainedHardwareRetry != nil,
                      let walletId = proof.onchainWalletId, hardwareTransactionLookup.hasWallet(walletId: walletId)
                else { continue }
                result[proof.requestId] = proof
            }
            return result
        } catch {
            logWarning("Failed to inspect retained hardware retries: \(error)")
            return [:]
        }
    }

    func pendingOnchainPayment(requestId: PaykitPaymentRequest.ID, identity: String) async throws -> PendingPaykitPaymentProof? {
        try await loadProofs().last {
            PubkyPublicKeyFormat.matches($0.identity, identity) && $0.requestId == requestId && $0.kind == .onchain && $0.paymentStarted
        }
    }

    /// The requests with a stored proof that names one of the wallet's transactions `txids`, which are in lower case.
    func requestIds(ofOnchainPayment txids: Set<String>) async throws -> Set<PaykitPaymentRequest.ID> {
        let proofs = try await loadProofs().filter { proof in
            proof.kind == .onchain && !proof.hasUnsupportedOnchainWallet &&
                [proof.paymentIdentifier, proof.proofData].contains { $0.map { txids.contains($0.lowercased()) } == true }
        }
        return Set(proofs.map(\.requestId))
    }

    /// The request that the wallet's payment `txids` was made for, and the profile that paid it. Nil when it was for none.
    ///
    /// A proof that waits for its delivery is stored here, a delivered one is only in the request's record. Without a
    /// profile the records cannot be asked, and a payment whose proof was delivered counts as one for no request.
    func requestOfOnchainPayment(_ txids: [String]) async throws -> (id: PaykitPaymentRequest.ID, payer: String)? {
        let txids = Set(txids.map { $0.lowercased() })
        func isNamed(_ txid: String?) -> Bool {
            txid.map { txids.contains($0.lowercased()) } == true
        }
        let stored = try await loadProofs().first {
            $0.kind == .onchain && !$0.hasUnsupportedOnchainWallet && (isNamed($0.paymentIdentifier) || isNamed($0.proofData))
        }
        if let stored {
            return (stored.requestId, stored.identity)
        }
        guard let payer = try await sdk.identityStatus()?.publicKey.flatMap(PubkyPublicKeyFormat.normalized) else { return nil }
        for record in try await sdk.paymentRequests() where record.localRole == .payer {
            for proof in record.paymentProofs {
                guard let values = Self.proofValues(proof.proof.exportText()), values["type"] == PaykitPaymentProofKind.onchain.rawValue,
                      isNamed(values["data"])
                else { continue }
                let period = proof.billingPeriod.flatMap { PaykitBillingPeriod(sdkPeriod: $0) }
                guard proof.billingPeriod == nil || period != nil else { throw PaykitPaymentRequestError.requestUnavailable }
                let id = PaykitPaymentRequest.ID(
                    paymentRequestId: record.paymentRequestId, counterparty: record.counterparty, billingPeriodStartsAt: period?.startsAt
                )
                return (id, payer)
            }
        }
        return nil
    }

    func protectedRequestIdsForSubscriptionCancellation(
        identity: String,
        subscriptionId: PaykitSubscription.ID
    ) async throws -> Set<PaykitPaymentRequest.ID> {
        return try await mutationLock.withLock {
            let proofs = try await loadProofs()
            let belongsToSubscription: (PendingPaykitPaymentProof) -> Bool = {
                PubkyPublicKeyFormat.matches($0.identity, identity) &&
                    $0.requestId.billingPeriodStartsAt != nil &&
                    $0.requestId.paymentRequestId == subscriptionId.paymentRequestId &&
                    $0.requestId.counterparty == subscriptionId.counterparty
            }
            let protectedRequestIds: Set<PaykitPaymentRequest.ID> = Set(proofs.compactMap { proof in
                guard belongsToSubscription(proof),
                      proof.paymentStarted || proof.paymentIdentifier != nil || proof.proofData != nil else { return nil }
                return proof.requestId
            })
            let remainingProofs = proofs.filter {
                !belongsToSubscription($0) || $0.hasUnsupportedOnchainWallet || $0.paymentStarted || $0.paymentIdentifier != nil || $0
                    .proofData != nil
            }
            if remainingProofs != proofs {
                try await persist(remainingProofs)
            }
            return protectedRequestIds
        }
    }

    func consumeOnchainPaymentResolution(_ resolution: PaykitOnchainPaymentResolution, activeIdentity: String?) async {
        if resolution.walletId != WalletScope.default {
            guard PubkyPublicKeyFormat.matches(activeIdentity, resolution.identity),
                  await PubkyPublicKeyFormat.matches((try? sdk.identityStatus())?.publicKey, resolution.identity)
            else {
                if Self.onchainPaymentResolutionSubject.value == resolution {
                    Self.onchainPaymentResolutionSubject.send(nil)
                }
                return
            }
            do {
                let consumed: PendingPaykitPaymentProof? = try await mutationLock.withLock {
                    var proofs = try await loadProofs()
                    guard let index = proofs.firstIndex(where: {
                        PubkyPublicKeyFormat.matches($0.identity, resolution.identity) && $0.requestId == resolution.requestId &&
                            $0.onchainWalletId == resolution.walletId && $0.kind == .onchain &&
                            $0.paymentIdentifier?.caseInsensitiveCompare(resolution.transactionId) == .orderedSame &&
                            $0.proofData?.caseInsensitiveCompare(resolution.transactionId) == .orderedSame &&
                            $0.onchainAcceptanceVerified == true && $0.onchainLocalFollowupComplete == true &&
                            $0.onchainResolutionAwaitingConsumption == true
                    }) else { return nil }
                    proofs[index].onchainResolutionAwaitingConsumption = false
                    try await persist(proofs)
                    return proofs[index]
                }
                if let consumed {
                    submitInBackground(consumed)
                }
            } catch {
                logWarning("Failed to acknowledge the original hardware payment resolution: \(error)")
                return
            }
        }
        guard Self.onchainPaymentResolutionSubject.value == resolution else { return }
        Self.onchainPaymentResolutionSubject.send(nil)
    }

    private func currentIdentity() async throws -> String {
        guard let identityStatus = try await sdk.identityStatus(),
              let publicKey = identityStatus.publicKey,
              let identity = PubkyPublicKeyFormat.normalized(publicKey)
        else { throw PaykitPaymentRequestError.requestUnavailable }
        return identity
    }

    func submitUsdtProof(_ proof: PendingPaykitPaymentProof) async -> Bool {
        guard proof.kind == .usdt else { return false }
        return await submit(proof)
    }

    @discardableResult
    private func submit(
        _ pendingProof: PendingPaykitPaymentProof, onlyIfRetained: Bool = false, priority: PaykitSdkOperationLock.Priority = .ordered
    ) async -> Bool {
        await submissionLock.withLock { await submitReady(pendingProof, onlyIfRetained: onlyIfRetained, priority: priority) }
    }

    private func submitReady(
        _ pendingProof: PendingPaykitPaymentProof, onlyIfRetained: Bool, priority: PaykitSdkOperationLock.Priority
    ) async -> Bool {
        guard !pendingProof.hasUnsupportedOnchainWallet ||
            pendingProof.onchainWalletId.map({ hardwareTransactionLookup.hasWallet(walletId: $0) }) == true,
            let proofData = pendingProof.proofData,
            pendingProof.kind != .onchain || pendingProof.onchainAcceptanceVerified == true else { return false }
        do {
            if onlyIfRetained {
                guard try await loadProofs().contains(pendingProof) else { return false }
            }
            let read = try await sdk.readPaymentRequests(
                counterparty: pendingProof.requestId.counterparty,
                expectedIdentity: pendingProof.identity
            )
            guard let identityStatus = read.identityStatus,
                  identityStatus.capability == .privateLinkCapable,
                  PubkyPublicKeyFormat.matches(identityStatus.publicKey, pendingProof.identity), let request = read.paymentRequests.first(where: {
                      $0.paymentRequestId == pendingProof.requestId.paymentRequestId &&
                          PubkyPublicKeyFormat.matches($0.counterparty, pendingProof.requestId.counterparty)
                  }) else { return false }

            let proofText = try Self.proofText(kind: pendingProof.kind, data: proofData)
            let isAlreadyQueued = request.paymentProofs.contains(where: {
                Self.billingPeriod($0.billingPeriod, matches: pendingProof.billingPeriod) &&
                    $0.paymentAppId == pendingProof.paymentAppId &&
                    $0.conversionQuoteId == pendingProof.conversionQuoteId &&
                    $0.paymentEndpointIdentifier == pendingProof.paymentEndpointIdentifier &&
                    Self.proofValues($0.proof.exportText()) == Self.proofValues(proofText)
            })

            if !isAlreadyQueued {
                _ = try await sdk.submitPaymentProof(
                    counterparty: pendingProof.requestId.counterparty,
                    paymentRequestId: pendingProof.requestId.paymentRequestId,
                    proof: Paykit.PaymentProofSubmission(
                        billingPeriod: pendingProof.billingPeriod?.sdkValue,
                        paymentAppId: pendingProof.paymentAppId,
                        paymentEndpointIdentifier: pendingProof.paymentEndpointIdentifier,
                        allowanceId: pendingProof.allowanceId,
                        conversionQuoteId: pendingProof.conversionQuoteId,
                        proof: Paykit.PrivateJsonObject(text: proofText)
                    ),
                    priority: priority
                )
                logInfo("Queued a Paykit payment proof for private delivery")
            }
            // The SDK queue is durable; delivery must not hold the proof submission lock.
            Task { [sdk, logWarning] in
                do {
                    _ = try await sdk.processOutboundPrivateMessages(
                        counterparty: pendingProof.requestId.counterparty,
                        priority: .background,
                        expectedIdentity: pendingProof.identity
                    )
                } catch {
                    logWarning("Paykit payment proof remains queued for private delivery: \(error)")
                }
            }
            if pendingProof.kind != .usdt {
                await removeRequestProofs(pendingProof)
            }
            return true
        } catch {
            logWarning("Failed to queue a Paykit payment proof: \(error)")
            return false
        }
    }

    private func loadProofs() async throws -> [PendingPaykitPaymentProof] {
        try await store.load()
    }

    private func persist(_ proofs: [PendingPaykitPaymentProof]) async throws {
        try await store.save(proofs)
        Self.proofStateChangedSubject.send()
    }

    private func submitInBackground(_ proof: PendingPaykitPaymentProof, priority: PaykitSdkOperationLock.Priority = .ordered) {
        Task { [weak self] in await self?.submit(proof, onlyIfRetained: true, priority: priority) }
    }

    private func removeRequestProofs(_ proof: PendingPaykitPaymentProof) async {
        await removeProofs {
            PubkyPublicKeyFormat.matches($0.identity, proof.identity) &&
                $0.requestId == proof.requestId &&
                (!$0.hasUnsupportedOnchainWallet || $0 == proof) &&
                (!$0.hasUnsupportedOnchainWallet || $0.onchainResolutionAwaitingConsumption != true)
        }
    }

    private func removeRequestProofs(
        _ request: PaykitPaymentRequest,
        where shouldRemove: (PendingPaykitPaymentProof) -> Bool
    ) async {
        let identity = try? await currentIdentity()
        await mutationLock.withLock {
            await removeRequestProofsLocked(request, identity: identity, where: shouldRemove)
        }
    }

    private func removeRequestProofsLocked(
        _ request: PaykitPaymentRequest,
        identity: String?,
        where shouldRemove: (PendingPaykitPaymentProof) -> Bool
    ) async {
        do {
            let pendingProofs = try await loadProofs()
            let candidates = pendingProofs.filter { $0.requestId == request.id && shouldRemove($0) }
            let candidateIdentities = Set(candidates.compactMap { PubkyPublicKeyFormat.normalized($0.identity) })
            guard let targetIdentity = identity ?? (candidateIdentities.count == 1 ? candidateIdentities.first : nil) else { return }

            let remainingProofs = pendingProofs.filter {
                !($0.requestId == request.id &&
                    PubkyPublicKeyFormat.matches($0.identity, targetIdentity) &&
                    shouldRemove($0))
            }
            guard remainingProofs != pendingProofs else { return }
            try await persist(remainingProofs)
        } catch {
            logWarning("Failed to clear a pending Paykit payment proof: \(error)")
        }
    }

    @discardableResult
    private func removeProofs(where shouldRemove: (PendingPaykitPaymentProof) -> Bool) async -> Bool {
        await mutationLock.withLock {
            await removeProofsLocked(where: shouldRemove)
        }
    }

    @discardableResult
    private func removeProofsLocked(where shouldRemove: (PendingPaykitPaymentProof) -> Bool) async -> Bool {
        do {
            let pendingProofs = try await loadProofs()
            let remainingProofs = pendingProofs.filter { !shouldRemove($0) }
            guard remainingProofs != pendingProofs else { return true }
            try await persist(remainingProofs)
            return true
        } catch {
            logWarning("Failed to clear a pending Paykit payment proof: \(error)")
            return false
        }
    }

    static func isDefiniteOnchainPreBroadcastFailure(_ error: Error) -> Bool {
        let underlyingError = (error as? AppError)?.underlyingError ?? error
        if underlyingError as? PaykitPaymentRequestError == .requestExpired {
            return true
        }
        if let serviceError = underlyingError as? CustomServiceError {
            switch serviceError {
            case .nodeNotSetup, .nodeNotStarted:
                return true
            default:
                return false
            }
        }
        guard let nodeError = underlyingError as? NodeError else { return false }

        switch nodeError {
        case .NotRunning, .OnchainTxCreationFailed, .OnchainWalletAccountNotRegistered,
             .OnchainTxSigningFailed, .WalletOperationFailed, .PersistenceFailed, .InvalidAddress, .InvalidAmount, .InvalidNetwork,
             .InvalidFeeRate, .InsufficientFunds, .CoinSelectionFailed, .NoSpendableOutputs:
            return true
        default:
            return false
        }
    }

    private static func endpoint(_ identifier: String, supports kind: PaykitPaymentProofKind) -> Bool {
        guard let methodId = PublicPaykitService.MethodId(rawValue: identifier) else { return false }
        switch kind {
        case .lightning:
            return methodId == .bitcoinLightningBolt11 || methodId == .bitcoinLightningLnurl
        case .onchain:
            return methodId.onchainNetwork != nil
        case .usdt:
            return methodId == .usdtArbitrum
        }
    }

    private static func preimage(_ preimage: String, matchesPaymentHash paymentHash: String) -> Bool {
        guard let bytes = data(hex: preimage), bytes.count == 32 else { return false }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            .caseInsensitiveCompare(paymentHash) == .orderedSame
    }

    private static func isHex(_ value: String, byteCount: Int) -> Bool {
        data(hex: value)?.count == byteCount
    }

    private static func data(hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2), hex.allSatisfy(\.isHexDigit) else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let nextIndex = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< nextIndex], radix: 16) else { return nil }
            data.append(byte)
            index = nextIndex
        }
        return data
    }

    private static func proofText(kind: PaykitPaymentProofKind, data: String) throws -> String {
        if kind == .usdt {
            return data
        }
        let values = ["data": data, "type": kind.rawValue]
        let encoded = try JSONSerialization.data(
            withJSONObject: values,
            options: [.sortedKeys]
        )
        return String(decoding: encoded, as: UTF8.self)
    }

    private static func proofValues(_ text: String) -> [String: String]? {
        guard let data = text.data(using: .utf8),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return nil }
        return values
    }

    private static func billingPeriod(_ sdkPeriod: Paykit.BillingPeriod?, matches period: PaykitBillingPeriod?) -> Bool {
        switch (sdkPeriod.flatMap(PaykitBillingPeriod.init), period) {
        case (nil, nil):
            true
        case let (sdkPeriod?, period?):
            sdkPeriod == period
        default:
            false
        }
    }
}

/// What dropping a Spark withdrawal's started proof did.
enum SparkProofRelease: Equatable {
    /// The withdrawal's started proof is gone.
    case released
    /// The withdrawal never started a proof: a kill came before it, or a direct send owns the request's proof.
    case nothingStarted
    /// The proof could not be dropped, so it stays for a retry.
    case failed
}
