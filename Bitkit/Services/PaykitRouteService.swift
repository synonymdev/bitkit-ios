import BitkitCore
import Foundation
import Paykit

/// A contact payment bitkit-core's Paykit router picks the way for: the contact's bitcoin endpoints, whether a Spark leg
/// may reach its on-chain ones, the leg once the router picked one, and the decoded invoice and LNURL a Direct pick pays.
struct PaykitRouteUi: Equatable {
    let endpoints: [PaykitEndpoint]
    var offersSparkLeg: Bool
    var serviceLeg: ServiceRouteLeg?
    var invoice: LightningInvoice?
    var lnurl: LnurlPayData?
    /// What a request costs exactly at the LNURL; nil for a contact.
    var requestMsats: UInt64?

    var deliveredSat: UInt64? {
        serviceLeg?.deliveredSat
    }

    var totalFeeSat: UInt64? {
        serviceLeg.map { $0.debitSat.saturatingSub($0.deliveredSat) }
    }

    var onchainEndpoints: [PaykitEndpoint] {
        endpoints.filter(\.isOnchain)
    }
}

extension PaykitEndpoint {
    var isOnchain: Bool {
        PaykitDestinationKind(endpoint: methodId) == .onchain
    }

    var isLnurl: Bool {
        PaykitDestinationKind(endpoint: methodId) == .lnurl
    }
}

/// Routes every bitcoin contact payment through bitkit-core's Paykit router: Direct pays one of the contact's
/// endpoints, Service pays through a service the wallet holds a balance on (a Spark withdrawal to the contact's on-chain
/// address), None pays nothing.
enum PaykitRouteService {
    /// The source the payment is paid from, as picked on the amount screen.
    enum Source {
        case spending
        case savings
    }

    typealias Router = (PaykitRouteUi, UInt64, Source, UInt64, UInt64) async throws -> PaykitRoute

    static let router: Router = {
        try await route($0, amountSats: $1, source: $2, lightningSpendableSats: $3, onchainSpendableSats: $4)
    }

    /// How long a payment on screen waits for its route: as long as the transfer's Confirm waits for Spark's fee, whose
    /// quote can take minutes and has no limit of its own.
    static let screenTimeout: TimeInterval = 180

    /// Spark can carry a leg while it is ready, holds a sendable balance and no emergency exit spends it.
    @MainActor
    static var canRouteThroughSpark: Bool {
        let spark = SparkManager.shared
        return spark.isReady && !spark.isExiting && spark.sendableSats > 0
    }

    /// The route for a contact payment, or nil without bitcoin endpoints. A Spark leg is offered to a contact with an
    /// on-chain endpoint while Spark can route, whatever Lightning can pay, since the router still picks a direct payment
    /// that works.
    static func routeUi(for context: ContactPaymentContext, canRouteThroughSpark: Bool) -> PaykitRouteUi? {
        let endpoints = context.destinations
            .filter { $0.kind != .usdt }
            .map { PaykitEndpoint(methodId: $0.endpoint, value: $0.value) }
        guard !endpoints.isEmpty else { return nil }
        let offersSparkLeg = canRouteThroughSpark && endpoints.contains(where: \.isOnchain)
        return PaykitRouteUi(endpoints: endpoints, offersSparkLeg: offersSparkLeg, requestMsats: context.requestedLnurlMsats)
    }

    /// What the router is asked from `source`: Spending offers every endpoint but an LNURL whose limits refuse the amount,
    /// Savings only the on-chain ones.
    static func request(
        route: PaykitRouteUi,
        amountSats: UInt64,
        source: Source,
        lightningSpendableSats: UInt64,
        onchainSpendableSats: UInt64,
        serviceLegs: [ServiceRouteLeg]
    ) -> PaykitRouteRequest {
        switch source {
        case .spending:
            PaykitRouteRequest(
                amount: .sats(amountSats),
                contactEndpoints: route.endpoints.filter {
                    !$0.isLnurl || route.lnurl?.refusal(amountSats: amountSats, requestMsats: route.requestMsats) == nil
                },
                balances: PaykitBalance.sats(lightning: lightningSpendableSats, onchain: 0, network: Env.bitkitCoreNetwork),
                serviceLegs: serviceLegs,
                // Only bitkit-core's Pubky Swaps route reads these, and the app never asks it, so no swap comes back.
                providers: [],
                feeRateSatVb: 0
            )
        case .savings:
            PaykitRouteRequest(
                amount: .sats(amountSats),
                contactEndpoints: route.onchainEndpoints,
                balances: PaykitBalance.sats(lightning: 0, onchain: onchainSpendableSats, network: Env.bitkitCoreNetwork),
                serviceLegs: [],
                providers: [],
                feeRateSatVb: 0
            )
        }
    }

    /// Asks the router how to pay `amountSats` from `source`. The router pays directly before it weighs any leg, so a
    /// Spark leg to each on-chain endpoint is quoted only when the route offers one and no balance pays. Spark takes one
    /// contact withdrawal at a time, so while an earlier one's journal is open no leg is quoted and this throws
    /// `SparkWithdrawalSettling`.
    static func route(
        _ route: PaykitRouteUi,
        amountSats: UInt64,
        source: Source,
        lightningSpendableSats: UInt64,
        onchainSpendableSats: UInt64,
        quoteLegs: ([PaykitEndpoint], UInt64) async throws -> [ServiceRouteLeg] = { try await sparkLegs(to: $0, amountSats: $1) }
    ) async throws -> PaykitRoute {
        func pick(_ serviceLegs: [ServiceRouteLeg]) throws -> PaykitRoute {
            try paykitRoutePayment(
                request: request(
                    route: route,
                    amountSats: amountSats,
                    source: source,
                    lightningSpendableSats: lightningSpendableSats,
                    onchainSpendableSats: onchainSpendableSats,
                    serviceLegs: serviceLegs
                ),
                network: Env.bitkitCoreNetwork
            )
        }
        let direct = try pick([])
        guard case .none = direct, source == .spending, route.offersSparkLeg else { return direct }
        guard SparkManager.pendingContactWithdrawal == nil else { throw SparkWithdrawalSettling() }
        let serviceLegs = try await quoteLegs(route.onchainEndpoints, amountSats)
        return serviceLegs.isEmpty ? direct : try pick(serviceLegs)
    }

    /// Spark's leg to each of `endpoints`, from `quote`. Throws `SparkLegUnaffordable` when no leg is quoted and one
    /// was dropped because Spark's balance can't cover the amount and its fee.
    static func sparkLegs(
        to endpoints: [PaykitEndpoint],
        amountSats: UInt64,
        quote: (PaykitEndpoint, UInt64) async throws -> ServiceRouteLeg? = {
            try await SparkManager.shared.withdrawalRouteLeg(endpoint: $0, amountSats: $1)
        },
        isExiting: () async -> Bool = { @MainActor in SparkManager.shared.isExiting }
    ) async throws -> [ServiceRouteLeg] {
        var legs: [ServiceRouteLeg] = []
        var unaffordable: SparkLegUnaffordable?
        for endpoint in endpoints {
            do {
                if let leg = try await quote(endpoint, amountSats) {
                    legs.append(leg)
                }
            } catch {
                unaffordable = unaffordable ?? error as? SparkLegUnaffordable
                Logger.warn("No Spark route to \(endpoint.methodId): \(error)", context: "PaykitRoute")
            }
        }
        // An exit that started during a later quote spends what the earlier ones count on.
        if await isExiting() {
            return []
        }
        if legs.isEmpty, let unaffordable {
            throw unaffordable
        }
        return legs
    }

    /// Whether a Spark withdrawal carries `amountSats` on `route`, or nil when Lightning's limit decides. A withdrawal
    /// is paid from Spark's whole balance, so Lightning's limit never caps it: a quoted leg fits when its debit, fees
    /// included, does, and before the quote an amount the balance covers lets Continue ask for one.
    static func sparkWithdrawalValidity(route: PaykitRouteUi?, amountSats: UInt64, sparkBalanceSats: UInt64) -> Bool? {
        guard let route, route.offersSparkLeg, amountSats > 0 else { return nil }
        if let leg = route.serviceLeg, leg.deliveredSat == amountSats {
            return sparkBalanceSats >= leg.debitSat
        }
        return sparkBalanceSats >= amountSats ? true : nil
    }

    /// The answer of `ask`, or an error once `deadline` passes without one. A late answer is dropped.
    static func answer(by deadline: Date, _ ask: @escaping () async throws -> PaykitRoute) async throws -> PaykitRoute {
        let secondsLeft = deadline.timeIntervalSinceNow
        guard secondsLeft > 0 else { throw PaykitRouteTimedOut() }
        let answer = await SparkManager.firstOf(timeout: secondsLeft) { () -> Result<PaykitRoute, Error> in
            do {
                return try await .success(ask())
            } catch {
                return .failure(error)
            }
        }
        guard let answer else { throw PaykitRouteTimedOut() }
        return try answer.get()
    }

    /// What the router may spend over Lightning from `source`: Spending's whole max.
    static func lightningSpendableSats(source: Source, maxSendLightningSats: Int) -> UInt64 {
        source == .spending ? UInt64(max(0, maxSendLightningSats)) : 0
    }

    /// Whether a None route is a short balance rather than a contact Bitkit can't pay.
    static func isBalanceShort(amountSats: UInt64, lightningSpendableSats: UInt64, onchainSpendableSats: UInt64) -> Bool {
        amountSats > lightningSpendableSats.saturatingAdd(onchainSpendableSats)
    }
}

/// Only a Spark leg could pay, but an earlier contact withdrawal's journal is still open.
struct SparkWithdrawalSettling: Error {}

/// The router gave no answer in the time a payment on screen waits for one.
struct PaykitRouteTimedOut: Error {}

/// What the wallet can pay a contact from now, and what it still waits for after a start.
struct PaykitRouteWallet: Equatable {
    let isNodeRunning: Bool
    let hasChannels: Bool
    let hasUsableChannels: Bool
    let hasSyncedSavings: Bool
    let isSparkStarting: Bool
    let maxSendLightningSats: Int
    let spendableOnchainSats: Int

    /// Whether `source` may still find a way to pay once the wallet has started.
    func isStarting(for source: PaykitRouteService.Source) -> Bool {
        guard isNodeRunning else { return true }
        return switch source {
        case .spending: (hasChannels && !hasUsableChannels) || isSparkStarting
        case .savings: !hasSyncedSavings
        }
    }
}

/// What asking the router did to a contact payment.
enum PaykitRouteOutcome: Equatable {
    /// The send pays the endpoint the router picked.
    case direct
    /// The send pays through the service leg in `AppViewModel.paykitRoute`.
    case leg
    /// No route pays the contact; the app's copy says why.
    case refused
    /// No route pays the contact yet, and the caller asks again, so nothing was shown.
    case waiting
    /// The payment changed while the router answered, so its answer was dropped.
    case stale
    /// No balance or Spark leg pays it, and the caller has a Pubky Swaps route to try instead, so nothing was shown.
    case swapFallback
}

@MainActor
extension AppViewModel {
    /// Asks bitkit-core's router how to pay the contact from `source`. Direct switches the send to the endpoint it
    /// names, a service leg is kept in `paykitRoute` for Confirm, and none shows the app's copy, its reason going to the
    /// log only. A router that gives no answer by `deadline` is a payment without a route too.
    func routeContactPayment(
        _ route: PaykitRouteUi,
        amountSats: UInt64,
        source: PaykitRouteService.Source,
        lightningSpendableSats: UInt64,
        onchainSpendableSats: UInt64,
        request: PaykitIncomingRequest?,
        hasSwapFallback: Bool = false,
        holdsRefusal: Bool = false,
        deadline: Date = Date().addingTimeInterval(PaykitRouteService.screenTimeout),
        router: @escaping PaykitRouteService.Router = PaykitRouteService.router,
        detailsLimit: Duration = LnurlHelper.detailsLimit,
        decodeEndpoint: @escaping (String) async throws -> BitkitCore.Scanner = { try await decode(invoice: $0) }
    ) async -> PaykitRouteOutcome {
        var unrouted = route
        unrouted.serviceLeg = nil
        unrouted.invoice = route.invoice ?? scannedLightningInvoice
        unrouted.lnurl = route.lnurl ?? lnurlPayData
        let contactId = contactPaymentContext?.id
        paykitRoutingGeneration += 1
        let generation = paykitRoutingGeneration
        // A dismissed or replaced payment, a newer routing request (a new amount or source) or a source picked since
        // makes the answer stale, so it never lands on what followed it.
        // A short balance names itself first, then the limit of an LNURL that refused the amount (the router never saw
        // it), then a Spark leg the balance can't cover with its fee.
        func refuse(sparkLegShort: Bool) -> PaykitRouteOutcome {
            paykitRoute = unrouted
            guard !holdsRefusal else { return .waiting }
            let isBalanceShort = PaykitRouteService.isBalanceShort(
                amountSats: amountSats,
                lightningSpendableSats: lightningSpendableSats,
                onchainSpendableSats: onchainSpendableSats
            )
            if isBalanceShort || unrouted.lnurl.map({ validateLnurlAmount($0, amountSats: amountSats) }) != false {
                showNoPaykitRouteToast(isBalanceShort: isBalanceShort || sparkLegShort)
            }
            return .refused
        }
        let isCurrent = {
            self.contactPaymentContext?.id == contactId && self.paykitRoutingGeneration == generation &&
                (self.selectedWalletToPayFrom == .lightning) == (source == .spending) &&
                (self.paykitRoute.map { $0.endpoints == route.endpoints } ?? true)
        }
        do {
            // The known invoice and LNURL go to the router too, so it never picks an LNURL whose limits refuse the amount.
            let picked = try await PaykitRouteService.answer(by: deadline) { [unrouted] in
                try await router(unrouted, amountSats, source, lightningSpendableSats, onchainSpendableSats)
            }
            guard isCurrent() else { return .stale }
            switch picked {
            case let .direct(endpoint):
                paykitRoute = unrouted
                // A decode is a network fetch for an LNURL: the send it was for can change while it runs.
                guard let paid = await payDirectly(
                    endpoint, route: unrouted, detailsLimit: detailsLimit, decode: decodeEndpoint, isCurrent: isCurrent
                ) else {
                    return .stale
                }
                guard paid else { return .refused }
                if request != nil {
                    paykitPaymentTerms = paykitDestination
                }
                return .direct
            case let .service(leg):
                var routed = unrouted
                routed.serviceLeg = leg
                paykitRoute = routed
                selectedWalletToPayFrom = .lightning
                return .leg
            case let .none(reason):
                Logger.warn("Found no Paykit route: '\(reason)'", context: "PaykitRoute")
                if hasSwapFallback {
                    paykitRoute = unrouted
                    return .swapFallback
                }
                return refuse(sparkLegShort: false)
            case .swap:
                // The app never offers Pubky Swaps providers, so a swap route can't come back; it pays nothing either.
                Logger.warn("Found no Paykit route: 'Swap routes are unsupported'", context: "PaykitRoute")
                return refuse(sparkLegShort: false)
            }
        } catch is SparkWithdrawalSettling {
            Logger.warn("Found no Paykit route: an earlier Spark contact withdrawal is still settling", context: "PaykitRoute")
            guard isCurrent() else { return .stale }
            guard !holdsRefusal else { return refuse(sparkLegShort: false) }
            // A short balance and an LNURL limit name themselves first, as for any other refusal.
            let lnurlRefuses = unrouted.lnurl.map { lnurlRefusal($0, amountSats: amountSats) != nil } ?? false
            if lnurlRefuses || PaykitRouteService.isBalanceShort(
                amountSats: amountSats,
                lightningSpendableSats: lightningSpendableSats,
                onchainSpendableSats: onchainSpendableSats
            ) {
                return refuse(sparkLegShort: false)
            }
            paykitRoute = unrouted
            toast(
                type: .error,
                title: t("wallet__send_paykit_no_route__title"),
                description: t("wallet__send_paykit_withdrawal_settling__description"),
                accessibilityIdentifier: "PaykitRouteSettlingToast"
            )
            return .refused
        } catch let error as SparkLegUnaffordable {
            Logger.warn("Found no Paykit route: \(error)", context: "PaykitRoute")
            guard isCurrent() else { return .stale }
            // A Spark balance too small for the amount and fee leaves the payment to a swap provider when one can carry it.
            if hasSwapFallback {
                paykitRoute = unrouted
                return .swapFallback
            }
            return refuse(sparkLegShort: true)
        } catch {
            Logger.error("Failed to route Paykit payment: \(error)", context: "PaykitRoute")
            guard isCurrent() else { return .stale }
            guard !holdsRefusal else { return .waiting }
            showNoPaykitRouteToast(isBalanceShort: false)
            return .refused
        }
    }

    /// Asks the router for a payment that is on screen, and says that there is no way to pay only once the wallet has started
    /// and still has none, or once `isWaitOver`. A payment that `wasRefused` before is refused again without a second message.
    /// The router has `timeout` for its answer, however often it is asked here. No caller waits on once that is over.
    func routeContactPaymentOnScreen(
        _ route: PaykitRouteUi,
        amountSats: UInt64,
        source: PaykitRouteService.Source,
        request: PaykitIncomingRequest?,
        wallet: () -> PaykitRouteWallet,
        refreshBalances: () async -> Void,
        isWaitOver: Bool = false,
        wasRefused: Bool = false,
        timeout: TimeInterval = PaykitRouteService.screenTimeout,
        router: @escaping PaykitRouteService.Router = PaykitRouteService.router,
        decodeEndpoint: @escaping (String) async throws -> BitkitCore.Scanner = { try await decode(invoice: $0) }
    ) async -> PaykitRouteOutcome {
        let deadline = Date().addingTimeInterval(timeout)
        func ask(_ wallet: PaykitRouteWallet, holdsRefusal: Bool) async -> PaykitRouteOutcome {
            await routeContactPayment(
                route,
                amountSats: amountSats,
                source: source,
                lightningSpendableSats: PaykitRouteService.lightningSpendableSats(
                    source: source, maxSendLightningSats: wallet.maxSendLightningSats
                ),
                onchainSpendableSats: source == .savings ? UInt64(max(0, wallet.spendableOnchainSats)) : 0,
                request: request,
                holdsRefusal: holdsRefusal,
                deadline: deadline,
                router: router,
                decodeEndpoint: decodeEndpoint
            )
        }
        let contactId = contactPaymentContext?.id
        let first = await ask(wallet(), holdsRefusal: true)
        guard first == .waiting else { return first }

        // A channel is usable a moment before the wallet's limits count it, so they are read again before a refusal.
        let generation = paykitRoutingGeneration
        await refreshBalances()
        guard contactPaymentContext?.id == contactId, paykitRoutingGeneration == generation else { return .stale }
        let started = wallet()
        let isStarting = started.isStarting(for: source) && !isWaitOver
        let second = await ask(started, holdsRefusal: isStarting || wasRefused)
        guard second == .waiting else { return second }
        if isStarting {
            guard deadline <= Date() else { return .waiting }
            if !wasRefused {
                showNoPaykitRouteToast(isBalanceShort: false)
            }
        }
        return .refused
    }

    /// Picks how Spending pays the contact now, for a new review, after the way the user reviewed was gone or cost more:
    /// directly, through Spark, or by a Pubky Swap when the contact may be paid by one. False when Spending has no way
    /// left or the router gave no answer within `timeout`, which keeps the review as it was.
    func rerouteSpending(
        _ context: ContactPaymentContext,
        amountSats: UInt64,
        lightningSpendableSats: UInt64,
        savingsSats: UInt64,
        contacts: [PubkyContact],
        timeout: TimeInterval = PaykitRouteService.screenTimeout,
        router: @escaping PaykitRouteService.Router = PaykitRouteService.router,
        quoteSwap: (String, UInt64, UInt64) async throws -> PubkySwapRouteQuote? = {
            try await PaykitSpendingQuote.swap(address: $0, sats: $1, lightningSats: $2)
        }
    ) async -> Bool {
        let reviewedRoute = paykitRoute
        guard let route = reviewedRoute ?? PaykitRouteService.routeUi(for: context, canRouteThroughSpark: PaykitRouteService.canRouteThroughSpark)
        else { return false }
        // A swap is asked for below, so the router leaves the refusal of its own ways to the caller.
        let outcome = await routeContactPayment(
            route, amountSats: amountSats, source: .spending, lightningSpendableSats: lightningSpendableSats, onchainSpendableSats: 0,
            request: context.incomingPaymentRequest, hasSwapFallback: true,
            deadline: Date().addingTimeInterval(timeout), router: router
        )
        guard ownsContactPaymentContext(context) else { return false }
        if outcome == .direct || outcome == .leg {
            paykitSwapRoute = nil
            return true
        }
        let swap = paykitSwapRoute ?? scannedOnchainInvoice.flatMap {
            PubkySwapsRouteService.route(
                for: context, address: $0.address, onchainBalanceSats: savingsSats, lightningBalanceSats: lightningSpendableSats
            )
        }
        if outcome == .swapFallback, let swap, let quote = try? await quoteSwap(swap.endpoint.value, amountSats, lightningSpendableSats) {
            guard ownsContactPaymentContext(context) else { return false }
            paykitSwapRoute = swap.quoted(quote, contacts: contacts)
            return true
        }
        if ownsContactPaymentContext(context) {
            paykitRoute = reviewedRoute
        }
        return false
    }

    /// Switches the send to exactly the endpoint the router picked, clearing the other Lightning one. An earlier pick may
    /// have cleared the picked one, so it comes back from `route`; one never decoded is decoded here. Returns false when
    /// it cannot pay the endpoint, and nil when the send changed during a decode, writing nothing.
    private func payDirectly(
        _ endpoint: PaykitEndpoint,
        route: PaykitRouteUi,
        detailsLimit: Duration,
        decode: @escaping (String) async throws -> BitkitCore.Scanner,
        isCurrent: () -> Bool
    ) async -> Bool? {
        if endpoint.isOnchain {
            selectedWalletToPayFrom = .onchain
            if scannedOnchainInvoice.map({ OnchainAddress.isSame($0.address, endpoint.value) }) != true {
                scannedOnchainInvoice = OnChainInvoice(address: endpoint.value, amountSatoshis: 0, label: nil, message: nil, params: nil)
            }
            return true
        }
        selectedWalletToPayFrom = .lightning
        if endpoint.isLnurl {
            if let lnurl = lnurlPayData ?? route.lnurl {
                lnurlPayData = lnurl
            } else {
                // A route built once Spark became ready after the scan holds the contact's LNURL undecoded.
                let decoded = try? await LnurlHelper.decodeListed(endpoint.value, within: detailsLimit, decode)
                guard isCurrent() else { return nil }
                guard case let .lnurlPay(data) = decoded else {
                    Logger.warn("Failed to decode the LNURL endpoint the router picked", context: "PaykitRoute")
                    showNoPaykitRouteToast(isBalanceShort: false)
                    return false
                }
                lnurlPayData = data
                contactLnurlPayload = endpoint.value
                paykitRoute?.lnurl = data
            }
            scannedLightningInvoice = nil
            return true
        }
        let known = [scannedLightningInvoice, route.invoice].compactMap { $0 }
            .first { $0.bolt11.caseInsensitiveCompare(endpoint.value) == .orderedSame }
        if let known {
            scannedLightningInvoice = known
        } else {
            let decoded = try? await decode(endpoint.value)
            guard isCurrent() else { return nil }
            guard case let .lightning(invoice) = decoded else {
                Logger.warn("Failed to decode the Lightning endpoint the router picked", context: "PaykitRoute")
                showNoPaykitRouteToast(isBalanceShort: false)
                return false
            }
            scannedLightningInvoice = invoice
        }
        lnurlPayData = nil
        return true
    }

    func showNoPaykitRouteToast(isBalanceShort: Bool) {
        toast(
            type: .error,
            title: t(isBalanceShort ? "wallet__send_amount_exceeded__title" : "wallet__send_paykit_no_route__title"),
            description: t(isBalanceShort ? "wallet__send_amount_exceeded__description" : "wallet__send_paykit_no_route__description"),
            accessibilityIdentifier: isBalanceShort ? "PaykitRouteBalanceToast" : "PaykitRouteNoneToast"
        )
    }

    /// The route can restore an LNURL a BOLT11 pick cleared, so Amount checks its limits after routing.
    func validateRoutedLnurlAmount(amountSats: UInt64) -> Bool {
        guard let lnurlPayData else { return true }
        return validateLnurlAmount(lnurlPayData, amountSats: amountSats)
    }

    /// Why `lnurl` doesn't take `amountSats`, or for a request exactly what it asks for.
    func lnurlRefusal(_ lnurl: LnurlPayData, amountSats: UInt64) -> PaykitPaymentRefusal? {
        lnurl.refusal(amountSats: amountSats, requestMsats: contactPaymentContext?.requestedLnurlMsats)
    }

    /// Shows `lnurl`'s too-low or too-high toast when `lnurlRefusal` has one; true when it takes the amount.
    func validateLnurlAmount(_ lnurlPayData: LnurlPayData, amountSats: UInt64) -> Bool {
        guard let refusal = lnurlRefusal(lnurlPayData, amountSats: amountSats) else { return true }
        if refusal == .belowMinimum {
            let minimum = max(1, lnurlPayData.minSendableSat)
            toast(
                type: .error,
                title: t("wallet__lnurl_pay__error_min__title"),
                // The screens show whole sats, so a minimum that reads the same as the amount says nothing.
                description: minimum == amountSats ? nil : t(
                    "wallet__lnurl_pay__error_min__description",
                    variables: ["amount": CurrencyFormatter.formatSats(minimum)]
                ),
                accessibilityIdentifier: "LnurlPayAmountTooLowToast"
            )
        } else {
            toast(
                type: .error,
                title: t("wallet__lnurl_pay__error_max__title"),
                description: t("wallet__lnurl_pay__error_max__description"),
                accessibilityIdentifier: "LnurlPayAmountTooHighToast"
            )
        }
        return false
    }
}
