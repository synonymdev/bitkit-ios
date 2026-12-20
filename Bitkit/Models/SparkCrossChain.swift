import BigNumber
import BitkitCore
import BreezSdkSpark
import Foundation

/// Paying a USDT address from Spending: Breez's cross-chain route through Flashnet Orchestra turns Spark sats into USDT
/// delivered on the recipient's network. Route matching, quote mapping, error copy and the record of a sent transfer.
enum SparkCrossChain {
    nonisolated static let provider = "orchestra"

    /// The EVM chain id and USDT contract of each network Spending can pay a USDT address on, as bitkit-core's USDT
    /// module lists them. A network without both is never offered.
    nonisolated static func usdtToken(for destination: UsdtDestination) -> (chainId: UInt64, contract: String)? {
        switch destination {
        case .arbitrum: (42161, "0xfd086bc7cd5c481dcc9c85ebe478a1c0b69fcbb9")
        case .ethereum: (1, "0xdac17f958d2ee523a2206206994597c13d831ec7")
        case .polygon: (137, "0xc2132d05d31c914a87c6611c10748aeb04b58e8f")
        case .base: (8453, "0xfde4c96c8593536e31f229ea8f37b2ada2699bb2")
        case .bsc: (56, "0x55d398326f99059ff775485246999027b3197955")
        case .stable, .plasma, .solana, .tron: nil
        }
    }

    /// The Orchestra route that takes Spark bitcoin to USDT on `destination`, matched by chain id and contract, never by
    /// chain name.
    nonisolated static func route(in routes: [CrossChainRoutePair], for destination: UsdtDestination) -> CrossChainRoutePair? {
        routes.first { isRoute($0, to: destination) }
    }

    nonisolated static func isRoute(_ route: CrossChainRoutePair, to destination: UsdtDestination) -> Bool {
        guard let token = usdtToken(for: destination) else { return false }
        return route.provider == .orchestra
            && route.acceptedAssets.contains { $0.asset == .bitcoin }
            && route.chainId == String(token.chainId)
            && route.contractAddress?.caseInsensitiveCompare(token.contract) == .orderedSame
    }

    /// The sats a USDT amount (6 decimals) is worth at the BTC/USD rate, rounded up to whole sats; nil without a fresh rate.
    nonisolated static func sats(usdtAtomic: UInt64, rate: PaykitExchangeRate?, now: Date = Date()) -> UInt64? {
        guard usdtAtomic > 0, let price = try? rate?.value(at: now), price > 0 else { return nil }
        var value = Decimal(usdtAtomic) * 100 / price
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .up)
        guard rounded <= Decimal(UInt64.max) else { return nil }
        return NSDecimalNumber(decimal: rounded).uint64Value
    }

    /// An amount in an asset's base units as USDT's 6 decimals, rounded down unless `roundingUp`.
    nonisolated static func usdtAtomic(_ value: BInt, decimals: UInt32, roundingUp: Bool = false) -> UInt64 {
        usdtAtomic(value.description, decimals: decimals, roundingUp: roundingUp) ?? 0
    }

    nonisolated static func usdtAtomic(_ value: String, decimals: UInt32, roundingUp: Bool = false) -> UInt64? {
        guard var amount = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), amount >= 0 else { return nil }
        let shift = 6 - Int(decimals)
        amount = shift >= 0 ? amount * pow(Decimal(10), shift) : amount / pow(Decimal(10), -shift)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &amount, 0, roundingUp ? .up : .down)
        guard rounded <= Decimal(UInt64.max) else { return nil }
        return NSDecimalNumber(decimal: rounded).uint64Value
    }

    nonisolated static func expiry(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }

    /// What the review says for a failed quote or send, in the USDT send sheet's words.
    nonisolated static func message(for error: Error) -> String {
        switch error {
        case let SdkError.CrossChainAmountOutOfRange(reason: _, tooSmall: tooSmall, boundAmount: _, boundUsdCents: cents, docsUrl: _):
            let amount = cents.map { String($0).usdCents }
            if tooSmall {
                return amount.map { t("usdt__deposit_minimum", variables: ["amount": $0]) } ?? t("usdt__error_bridge_minimum")
            }
            return amount.map { t("usdt__deposit_maximum", variables: ["amount": $0]) } ?? t("usdt__error_bridge_maximum")
        case let SdkError.CrossChainRouteUnavailable(reason: _, temporary: temporary, docsUrl: _):
            return t(temporary ? "usdt__error_bridge_liquidity" : "usdt__error_route")
        case SdkError.CrossChainDisabled, SparkCrossChainError.routeUnavailable:
            return t("usdt__error_route")
        case SdkError.InsufficientFunds:
            return t("usdt__error_balance_spending")
        case let refused as ChannelFreeRailSendRefused:
            return refused.reason
        case SparkCrossChainError.quoteExpired:
            return t("usdt__error_quote_refreshed")
        case SparkCrossChainError.alreadySending, SparkCrossChainError.outcomeUnknown:
            return t("usdt__error_pending")
        case SparkCrossChainError.sentEarlier:
            return t("usdt__error_sent_earlier")
        case UsdtError.InvalidAmount:
            return t("usdt__error_amount")
        case PaykitAmountError.rateUnavailable:
            return t("wallet__payment_request_rate_unavailable")
        default:
            return t("usdt__error_network")
        }
    }

    /// Whether `sendPayment` failed before anything left the wallet, so no payment can exist for the attempt. Spark's
    /// own transfer can fail with `InvalidInput` too, so it counts only as the SDK's expiry check, made before the
    /// deposit: its message, with the quote expired on this clock.
    nonisolated static func isRefusedBeforeSending(_ error: Error, quoteExpiresAt: Date? = nil, now: Date = Date()) -> Bool {
        switch error {
        case is ChannelFreeRailSendRefused, SdkError.CrossChainAmountOutOfRange, SdkError.CrossChainRouteUnavailable,
             SdkError.CrossChainDisabled, SdkError.InsufficientFunds:
            true
        case let SdkError.InvalidInput(message):
            isExpired(quoteExpiresAt, now: now) && message.localizedCaseInsensitiveContains("quote has expired")
        default:
            false
        }
    }

    nonisolated static func isExpired(_ expiresAt: Date?, now: Date = Date()) -> Bool {
        expiresAt.map { now >= $0 } ?? false
    }

    /// The cross-chain send of an attempt in Spark's payments: its own payment by id, which the send's idempotency key
    /// fixes before it starts, so a deposit Orchestra's order was never saved on is found too; else, for a journal from
    /// before the key, a new send to the attempt's recipient for its quote (or amount) that Spark did not list before
    /// the attempt started.
    nonisolated static func matchingSend(_ attempt: SparkCrossChainAttempt, in payments: [BreezSdkSpark.Payment]) -> BreezSdkSpark.Payment? {
        // With the key, only its own payment is this send, so a missing one is never taken for another order.
        if let id = attempt.paymentId {
            return payments.first { $0.id == id }
        }
        let earlier = Set(attempt.earlierPaymentIds)
        return payments.first { payment in
            guard payment.paymentType == .send, !earlier.contains(payment.id), let order = payment.orchestraOrder,
                  order.recipientAddress.caseInsensitiveCompare(attempt.recipient) == .orderedSame
            else { return false }
            return order.quoteId == attempt.quoteId || UInt64(payment.amount.description) == attempt.amountSats
        }
    }

    /// What a journaled attempt does with Spark's payments: record its payment once listed; with `allowClear` (a sync
    /// completed after it started) and none listed, close it as never sent once past the expiry; else wait.
    nonisolated static func settlement(
        of attempt: SparkCrossChainAttempt,
        in payments: [BreezSdkSpark.Payment],
        allowClear: Bool,
        now: UInt64
    ) -> SparkCrossChainSettlement {
        if let payment = matchingSend(attempt, in: payments) {
            return .record(payment)
        }
        return allowClear && now >= attempt.startedAt + SparkCrossChainAttempt.expirySecs ? .closeUnsent : .wait
    }

    /// Settles a journaled attempt from Spark's payments: records its payment once listed, and closes one Spark doesn't
    /// list as never sent once the list follows a sync that started past the attempt's grace end (`startedAt` plus
    /// `expirySecs`), when the send call has ended. The sync is checked before the list is read, so a sync ending
    /// between the two never drops a listed send. Nil when the list can't be read.
    nonisolated static func settle(
        _ attempt: SparkCrossChainAttempt,
        now: UInt64,
        hasSynced: (UInt64) async -> Bool,
        listSends: () async -> [BreezSdkSpark.Payment]?
    ) async -> SparkCrossChainSettlement? {
        let graceEnd = attempt.startedAt + SparkCrossChainAttempt.expirySecs
        let synced = now >= graceEnd ? await hasSynced(graceEnd) : false
        guard let payments = await listSends() else { return nil }
        return settlement(of: attempt, in: payments, allowClear: synced, now: now)
    }

    /// Whether a listed cross-chain send may pay its recipient: not failed, nor its order failed or refunded.
    nonisolated static func mayHaveDelivered(_ payment: BreezSdkSpark.Payment) -> Bool {
        guard payment.status != .failed else { return false }
        switch payment.orchestraOrder.map({ SparkCrossChainStatus($0.status) }) {
        case .failed, .refunded: return false
        default: return true
        }
    }

    /// The record to show when a poll returns `fetched`: a settled order (delivered, failed or refunded) is never
    /// replaced by an older read of it that is still open, nor by a settled read without the delivered amount or
    /// transaction it holds, as one another device backed up.
    nonisolated static func latest(_ current: SparkCrossChainRecord?, fetched: SparkCrossChainRecord) -> SparkCrossChainRecord {
        guard let current, current.orderId == fetched.orderId, !current.status.isOpen else { return fetched }
        if fetched.status.isOpen {
            return current
        }
        let dropsDelivery = (fetched.deliveredAmount == nil && current.deliveredAmount != nil) || (fetched.txHash == nil && current.txHash != nil)
        return dropsDelivery ? current : fetched
    }

    /// Whether a cross-chain send is still open, so no other payment may start: one in flight now, or a journaled one
    /// still unsettled after a settle, whose payment may yet reach the recipient.
    nonisolated static func hasOpenSend(
        isSending: Bool,
        settle: () async -> Void,
        isJournaled: () -> Bool
    ) async -> Bool {
        if isSending {
            return true
        }
        guard isJournaled() else { return false }
        await settle()
        return isJournaled()
    }

    /// Whether to sync before settling an attempt: it is past its grace end and no sync started after that yet, so a
    /// settle alone would keep it open.
    nonisolated static func syncsBeforeSettling(_ attempt: SparkCrossChainAttempt, now: UInt64, hasSynced: (UInt64) async -> Bool) async -> Bool {
        let graceEnd = attempt.startedAt + SparkCrossChainAttempt.expirySecs
        guard now >= graceEnd else { return false }
        return await !hasSynced(graceEnd)
    }

    /// The record of a cross-chain send kept with its activity; nil for any other payment.
    nonisolated static func record(of payment: BreezSdkSpark.Payment, sourcePubkey: String?) -> SparkCrossChainRecord? {
        guard let order = payment.orchestraOrder else { return nil }
        return SparkCrossChainRecord(
            provider: provider,
            orderId: order.orderId,
            quoteId: order.quoteId,
            sourcePubkey: sourcePubkey,
            chain: order.chain,
            chainId: order.chainId,
            asset: order.asset,
            assetDecimals: order.assetDecimals,
            assetContract: order.assetContract,
            recipient: order.recipientAddress,
            estimatedAmount: order.estimatedOut.description,
            deliveredAmount: order.deliveredAmount?.description,
            txHash: order.externalTxHash,
            status: SparkCrossChainStatus(order.status)
        )
    }

    /// The recipient as the USDT payment URI its activity keeps as the invoice: an ERC-681 token transfer when the
    /// token's contract is known, as on Android.
    nonisolated static func paymentURI(recipient: String, destination: UsdtDestination) -> String {
        let token = usdtToken(for: destination)
        return paymentURI(recipient: recipient, chainId: token.map { String($0.chainId) }, contract: token?.contract)
    }

    nonisolated static func paymentURI(recipient: String, chainId: String?, contract: String?) -> String {
        let chain = chainId.map { "@\($0)" } ?? ""
        return contract.map { "ethereum:\($0)\(chain)/transfer?address=\(recipient)" } ?? "ethereum:\(recipient)\(chain)"
    }

    /// Whether a send's row needs no journal to stay current: Orchestra's order keeps it current, while a row from the
    /// journal is never written again once the journal closes, so it waits for Spark's transfer to settle.
    nonisolated static func isRecordedFinal(_ payment: BreezSdkSpark.Payment) -> Bool {
        payment.orchestraOrder != nil || payment.status != .pending
    }

    /// The activity state of a cross-chain send: failed with its payment or its order, sent once delivered, else pending.
    nonisolated static func activityStatus(of payment: BreezSdkSpark.Payment) -> BreezSdkSpark.PaymentStatus {
        guard payment.status != .failed else { return .failed }
        switch payment.orchestraOrder.map({ SparkCrossChainStatus($0.status) }) {
        case .failed, .refunded: return .failed
        case .completed: return payment.status
        case .pending, .refundNeeded, nil: return .pending
        }
    }
}

enum SparkCrossChainSettlement {
    case record(BreezSdkSpark.Payment)
    case closeUnsent
    case wait
}

enum SparkCrossChainError: Error, Equatable {
    /// The quote expired before the send; the review was quoted again.
    case quoteExpired
    /// Another cross-chain send is in flight, or this quote was already sent.
    case alreadySending
    /// Spark returned something other than a cross-chain quote.
    case unexpectedQuote
    /// Spending has no route to the recipient on the selected network.
    case routeUnavailable
    /// The send failed in a way that may have sent it; it stays journaled until Spark's payments settle it.
    case outcomeUnknown
    /// An earlier send to this recipient, whose outcome the user never saw, went out: this payment is refused once.
    case sentEarlier
}

/// A cross-chain quote as the review shows it. USDT amounts are in 6 decimals.
struct SparkCrossChainQuote {
    let prepared: PrepareSendPaymentResponse
    let destination: UsdtDestination
    let recipient: String
    let quoteId: String
    /// The USDT amount the payment is for, Orchestra's fee included, which the header, Payment and warnings show: the
    /// typed amount, or for a maximum what the recipient is quoted plus the fee, so Max and the same figure typed mean
    /// the same payment.
    let usdtAmount: UInt64
    let estimatedOut: UInt64
    let fee: UInt64
    let amountInSats: UInt64
    let sourceTransferFeeSats: UInt64
    let expiresAt: Date?
    let isMaximum: Bool

    /// A quote for another recipient than `requestedRecipient`, or without its quote id or a readable amount, is
    /// refused. One that isn't a maximum is refused too when it spends more than `requestedSats`, or quotes the
    /// recipient below the typed amount less its fee and the SDK's default 1% slippage.
    init(
        prepared: PrepareSendPaymentResponse,
        destination: UsdtDestination,
        usdtAmount: UInt64?,
        isMaximum: Bool,
        requestedSats: UInt64? = nil,
        requestedRecipient: String? = nil
    ) throws {
        guard let terms = prepared.paymentMethod.crossChainTerms, let quoteId = terms.quoteId, !quoteId.isEmpty,
              let amountInSats = UInt64(terms.amountIn.description),
              SparkCrossChain.usdtAtomic(terms.estimatedOut.description, decimals: UInt32(terms.route.decimals)) != nil,
              SparkCrossChain.usdtAtomic(terms.feeAmount.description, decimals: UInt32(terms.route.decimals)) != nil
        else { throw SparkCrossChainError.unexpectedQuote }
        if let requestedRecipient, terms.recipientAddress.caseInsensitiveCompare(requestedRecipient) != .orderedSame {
            throw SparkCrossChainError.routeUnavailable
        }
        // A quote over another network's route never stands for this destination.
        guard SparkCrossChain.isRoute(terms.route, to: destination) else { throw SparkCrossChainError.routeUnavailable }
        let decimals = UInt32(terms.route.decimals)
        self.prepared = prepared
        self.destination = destination
        recipient = terms.recipientAddress
        self.quoteId = quoteId
        estimatedOut = SparkCrossChain.usdtAtomic(terms.estimatedOut, decimals: decimals)
        fee = SparkCrossChain.usdtAtomic(terms.feeAmount, decimals: decimals, roundingUp: true)
        let (grossOut, grossOverflow) = estimatedOut.addingReportingOverflow(fee)
        self.usdtAmount = isMaximum ? (grossOverflow ? .max : grossOut) : usdtAmount ?? estimatedOut
        self.amountInSats = amountInSats
        sourceTransferFeeSats = terms.sourceTransferFeeSats
        expiresAt = SparkCrossChain.expiry(terms.expiresAt)
        self.isMaximum = isMaximum
        if !isMaximum {
            if let requestedSats, totalDebitSats > requestedSats {
                throw SparkCrossChainError.routeUnavailable
            }
            if let usdtAmount {
                let (withFee, feeOverflow) = estimatedOut.addingReportingOverflow(fee)
                let (floor, slippageOverflow) = withFee.addingReportingOverflow(usdtAmount / 100)
                if !feeOverflow, !slippageOverflow, floor < usdtAmount {
                    throw SparkCrossChainError.routeUnavailable
                }
            }
        }
    }

    /// What Spending pays: the sats Orchestra receives plus the Spark transfer fee.
    var totalDebitSats: UInt64 {
        let (total, overflow) = amountInSats.addingReportingOverflow(sourceTransferFeeSats)
        return overflow ? .max : total
    }

    /// Whether `balanceSats` covers the Spending debit.
    func fitsBalance(_ balanceSats: UInt64) -> Bool {
        SparkManager.fitsBalance(amountSats: amountInSats, feeSats: sourceTransferFeeSats, balanceSats: balanceSats)
    }

    /// The quote can still be sent: more than 5 seconds left, as the USDT path reuses its quotes.
    func isFresh(now: Date = Date()) -> Bool {
        expiresAt.map { $0.timeIntervalSince(now) > 5 } ?? false
    }

    func matches(recipient: String, usdtAmount: UInt64?, destination: UsdtDestination, now: Date = Date()) -> Bool {
        self.recipient.caseInsensitiveCompare(recipient) == .orderedSame && self.destination == destination
            && (isMaximum ? usdtAmount == nil : self.usdtAmount == usdtAmount) && isFresh(now: now)
    }
}

/// A cross-chain send journaled before `sendPayment`, so the payment is found again if the send throws or the app is
/// killed while it runs.
struct SparkCrossChainAttempt: Codable, Equatable {
    let quoteId: String
    let recipient: String
    let amountSats: UInt64
    let startedAt: UInt64
    var earlierPaymentIds: [String]
    /// The send's payment id: its idempotency key, which Spark uses as the deposit's transfer id.
    var paymentId: String?
    /// The recipient's USDT payment URI, the activity's invoice when Spark lists the deposit without Orchestra's order.
    var invoice: String?
    /// Whether the user saw the send go out, so settling it later holds no payment to its recipient. Optional, so a
    /// journal saved before it still decodes.
    var isOutcomeSeen: Bool?

    nonisolated static let expirySecs: UInt64 = 600
}

/// Lets one cross-chain send run at a time, and each quote be sent once.
struct SparkCrossChainSendGuard {
    private(set) var isSending = false
    private(set) var sentQuoteIds: Set<String> = []

    mutating func claim(quoteId: String) -> Bool {
        guard !isSending, !sentQuoteIds.contains(quoteId) else { return false }
        isSending = true
        return true
    }

    /// Ends the send; a quote that may have been sent can't be sent again.
    mutating func release(quoteId: String, mayHaveSent: Bool) {
        isSending = false
        if mayHaveSent {
            sentQuoteIds.insert(quoteId)
        }
    }
}

/// The outcome-unknown sends that a settle found listed, after the user was told each is pending, as the payment id of
/// the send by its lowercase recipient: the next payment to each is refused once, so it isn't paid twice by a retry,
/// then its hold ends. Stored, so a relaunch keeps it.
struct SparkCrossChainSettledHold: Codable, Equatable {
    private(set) var paymentIds: [String: String] = [:]

    /// Holds `recipient` for the send `paymentId`; one with no id is never released by `release`, only consumed.
    mutating func hold(recipient: String, paymentId: String?) {
        paymentIds[recipient.lowercased()] = paymentId ?? ""
    }

    /// Whether a payment to `recipient` is refused now; true once for each held recipient, never for another.
    mutating func consume(recipient: String) -> Bool {
        paymentIds.removeValue(forKey: recipient.lowercased()) != nil
    }

    /// Ends the hold on `recipient` only when the send `paymentId` set it: a later send to it may hold it since.
    mutating func release(recipient: String, paymentId: String) {
        let key = recipient.lowercased()
        if paymentIds[key] == paymentId {
            paymentIds.removeValue(forKey: key)
        }
    }
}

/// Orchestra's record of a cross-chain send, as bitkit-core's `CrossChainTransfer` stores it on the activity
/// (`LightningActivity.crossChain`). Amounts are in the asset's base units (`assetDecimals`), as decimal strings.
struct SparkCrossChainRecord: Equatable {
    let provider: String
    let orderId: String
    let quoteId: String?
    /// The paying wallet's Spark identity public key (hex).
    let sourcePubkey: String?
    let chain: String
    let chainId: String?
    let asset: String
    let assetDecimals: UInt32
    let assetContract: String?
    let recipient: String
    let estimatedAmount: String
    let deliveredAmount: String?
    let txHash: String?
    let status: SparkCrossChainStatus

    /// What the recipient got, or was quoted, in USDT's 6 decimals, and whether it is only the estimate.
    var receivedUsdt: (amount: UInt64, isEstimate: Bool)? {
        if let delivered = deliveredAmount.flatMap({ SparkCrossChain.usdtAtomic($0, decimals: assetDecimals) }) {
            return (delivered, false)
        }
        return SparkCrossChain.usdtAtomic(estimatedAmount, decimals: assetDecimals).map { ($0, true) }
    }

    /// The delivery transaction on the chain's explorer, for the chains the app links to one.
    var explorerURL: URL? {
        guard let txHash, destination == .arbitrum else { return nil }
        return URL(string: "https://arbiscan.io/tx/" + txHash)
    }

    var destination: UsdtDestination? {
        guard let chainId else { return nil }
        let destinations: [UsdtDestination] = [.arbitrum, .ethereum, .polygon, .base, .bsc]
        return destinations.first { SparkCrossChain.usdtToken(for: $0).map { String($0.chainId) } == chainId }
    }
}

extension SparkCrossChainRecord {
    nonisolated init(_ transfer: CrossChainTransfer) {
        self.init(
            provider: transfer.provider,
            orderId: transfer.orderId,
            quoteId: transfer.quoteId,
            sourcePubkey: transfer.sourcePubkey,
            chain: transfer.chain,
            chainId: transfer.chainId,
            asset: transfer.asset,
            assetDecimals: transfer.assetDecimals,
            assetContract: transfer.assetContract,
            recipient: transfer.recipient,
            estimatedAmount: transfer.estimatedAmount,
            deliveredAmount: transfer.deliveredAmount,
            txHash: transfer.txHash,
            status: SparkCrossChainStatus(transfer.status)
        )
    }

    /// The record as bitkit-core stores it on the activity.
    nonisolated var transfer: CrossChainTransfer {
        CrossChainTransfer(
            provider: provider,
            orderId: orderId,
            quoteId: quoteId,
            sourcePubkey: sourcePubkey,
            chain: chain,
            chainId: chainId,
            asset: asset,
            assetDecimals: assetDecimals,
            assetContract: assetContract,
            recipient: recipient,
            estimatedAmount: estimatedAmount,
            deliveredAmount: deliveredAmount,
            txHash: txHash,
            status: status.transferStatus
        )
    }
}

/// Mirrors bitkit-core's `CrossChainTransferStatus`.
enum SparkCrossChainStatus: Equatable {
    case pending
    case completed
    case failed
    case refundNeeded
    case refunded

    /// The order can still change: delivering, or waiting for its refund.
    var isOpen: Bool {
        self == .pending || self == .refundNeeded
    }

    init(_ status: BreezSdkSpark.ConversionStatus) {
        switch status {
        case .pending: self = .pending
        case .completed: self = .completed
        case .failed: self = .failed
        case .refundNeeded: self = .refundNeeded
        case .refunded: self = .refunded
        }
    }

    nonisolated init(_ status: CrossChainTransferStatus) {
        switch status {
        case .pending: self = .pending
        case .completed: self = .completed
        case .failed: self = .failed
        case .refundNeeded: self = .refundNeeded
        case .refunded: self = .refunded
        }
    }

    nonisolated var transferStatus: CrossChainTransferStatus {
        switch self {
        case .pending: .pending
        case .completed: .completed
        case .failed: .failed
        case .refundNeeded: .refundNeeded
        case .refunded: .refunded
        }
    }
}

/// The fields of a cross-chain quote the app reads, taken in one place with every label of the 0.28.3 bindings.
struct SparkCrossChainTerms {
    let route: CrossChainRoutePair
    let recipientAddress: String
    let amountIn: BInt
    let estimatedOut: BInt
    let feeAmount: BInt
    let sourceTransferFeeSats: UInt64
    let expiresAt: String
    let quoteId: String?
}

/// An Orchestra order as a payment's conversion info reports it, without its read token.
struct SparkOrchestraOrder {
    let orderId: String
    let quoteId: String
    let chain: String
    let chainId: String?
    let asset: String
    let recipientAddress: String
    let estimatedOut: BInt
    let deliveredAmount: BInt?
    let externalTxHash: String?
    let status: BreezSdkSpark.ConversionStatus
    let assetDecimals: UInt32
    let assetContract: String?
}

extension SendPaymentMethod {
    var crossChainTerms: SparkCrossChainTerms? {
        guard case let .crossChainAddress(
            route: route,
            recipientAddress: recipientAddress,
            amountIn: amountIn,
            assetAmountIn: _,
            estimatedOut: estimatedOut,
            feeAmount: feeAmount,
            serviceFeeAmount: _,
            serviceFeeAsset: _,
            serviceFeeAssetDecimals: _,
            sourceTransferFeeSats: sourceTransferFeeSats,
            feeMode: _,
            expiresAt: expiresAt,
            providerContext: providerContext
        ) = self else { return nil }
        let quoteId: String? = if case let .orchestra(quoteId: quoteId, depositAddress: _, depositAmount: _) = providerContext {
            quoteId
        } else {
            nil
        }
        return SparkCrossChainTerms(
            route: route,
            recipientAddress: recipientAddress,
            amountIn: amountIn,
            estimatedOut: estimatedOut,
            feeAmount: feeAmount,
            sourceTransferFeeSats: sourceTransferFeeSats,
            expiresAt: expiresAt,
            quoteId: quoteId
        )
    }
}

extension BreezSdkSpark.Payment {
    var orchestraOrder: SparkOrchestraOrder? {
        guard case let .spark(invoiceDetails: _, htlcDetails: _, conversionInfo: info) = details,
              case let .orchestra(
                  orderId: orderId,
                  quoteId: quoteId,
                  readToken: _,
                  chain: chain,
                  chainId: chainId,
                  asset: asset,
                  recipientAddress: recipientAddress,
                  assetAmountIn: _,
                  estimatedOut: estimatedOut,
                  deliveredAmount: deliveredAmount,
                  externalTxHash: externalTxHash,
                  status: status,
                  feeAmount: _,
                  serviceFeeAmount: _,
                  serviceFeeAsset: _,
                  serviceFeeAssetDecimals: _,
                  assetDecimals: assetDecimals,
                  assetContract: assetContract
              )? = info
        else { return nil }
        return SparkOrchestraOrder(
            orderId: orderId,
            quoteId: quoteId,
            chain: chain,
            chainId: chainId,
            asset: asset,
            recipientAddress: recipientAddress,
            estimatedOut: estimatedOut,
            deliveredAmount: deliveredAmount,
            externalTxHash: externalTxHash,
            status: status,
            assetDecimals: assetDecimals,
            assetContract: assetContract
        )
    }
}
