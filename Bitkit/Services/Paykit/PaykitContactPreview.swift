import BitkitCore
import Foundation
import Paykit

/// The payee's details are no longer the ones the user reviewed, so Paykit paid nothing. The review is shown again with the
/// new ones, and only another approval pays. Also when the request ended meanwhile: its review closes and says so.
struct PaykitDestinationChanged: Error, Equatable {}

@MainActor
extension AppViewModel {
    /// Asks Paykit where a payment of `amount` to the contact goes, so the review shows exactly that and the payment names
    /// it. Until the user entered the amount, only the ways to pay were known. A request names its own amount.
    ///
    /// Nothing is asked when the send already shows this amount, unless `again`. A hardware wallet is no longer the source
    /// once the payment goes over Lightning. Returns whether it still pays the destination it paid before.
    @discardableResult
    func previewContactPayment(
        _ amount: PaykitAmount,
        again: Bool = false,
        hwSend: HwSendCoordinator? = nil,
        host: PaykitRequestsHost = PaykitWalletRequests.shared,
        detailsLimit: Duration = LnurlHelper.detailsLimit,
        decodeInvoice: @escaping (String) async throws -> BitkitCore.Scanner = { try await decode(invoice: $0) }
    ) async throws -> Bool {
        guard let context = contactPaymentContext, context.incomingPaymentRequest == nil else { return true }
        let asked = context.destinations.filter { $0.price?.asset == amount.asset }
        guard again || asked.contains(where: { $0.price != amount }) else { return true }
        let paid = paykitDestination
        let generation = sendStateGeneration
        func checkCurrent() throws {
            guard !Task.isCancelled, sendStateGeneration == generation, ownsContactPaymentContext(context), context.isPayerSignedIn else {
                throw CancellationError()
            }
        }

        func destinations(isPublic: Bool) async throws -> [PaykitDestination] {
            try await host.destinations(
                ofContact: context.publicKey,
                amount: amount.asset == .usdt ? PaykitUsdt.amount(units: amount.atomic) : PaykitBitcoin.amount(sats: amount.atomic),
                isEntered: true, isPublic: isPublic
            )
        }
        let fresh: [PaykitDestination]
        do {
            // A contact paid at its public details may have shared its own since.
            fresh = try await PaykitDispatchWait.$isShown.withValue({ [weak self] in self?.sendStateGeneration == generation }) {
                try await host.stoppingWaits {
                    try await PaykitContactPayment.privateFirst(
                        context.publicKey, sharedOwn: asked.first?.isPublic != true, host: host, destinations
                    )
                }
            }
        } catch {
            let error = await PaykitContactPayment.checked(error, host: host)
            // Nor is anything told of a payment the send no longer shows, or to another identity than the one that asked.
            try checkCurrent()
            // A paused wallet has a text of its own, which the refusal's message would replace
            guard let error = error as? WalletError, !PaykitWalletPause.isRefusal(error) else { throw error }
            throw PaykitSendRefused(
                reason: PaykitWalletRequests.failure(of: error)?.code() ?? "no preview", message: t(PaykitContactPayment.messageKey(for: error))
            )
        }
        try checkCurrent()
        var refreshed = context
        refreshed.destinations = fresh + context.destinations.filter { $0.price?.asset != amount.asset }
        if amount.asset == .btc {
            let details: ContactDetails
            do {
                details = try await decodedDetails(of: fresh, amountSats: amount.atomic) {
                    try await LnurlHelper.decodeListed($0, within: detailsLimit, decodeInvoice)
                }
            } catch {
                try checkCurrent()
                throw error
            }
            try checkCurrent()
            refreshed.destinations = refreshed.destinations.namingLnurl(details.lnurlPayload)
            show(details, of: refreshed, hwSend: hwSend)
        }
        // What the user was asked meanwhile stays with the payment.
        refreshed.payAgain = contactPaymentContext?.payAgain
        contactPaymentContext = refreshed
        return isPaid(at: paid)
    }

    private func isPaid(at destination: PaykitDestination?) -> Bool {
        paykitDestination?.endpoint == destination?.endpoint && paykitDestination?.payload == destination?.payload
    }

    /// The send a swipe on a review is for. There is none before a payment is decoded, nor once a link took Send over: until the
    /// link's own review opens, Send holds the link's payment with the amount before it.
    func reviewedSendGeneration(ownsSend: Bool) -> UUID? {
        ownsSend && hasSendPaymentTarget ? sendStateGeneration : nil
    }

    /// For after a payment's warnings and authentication: a link opened meanwhile may have replaced the send of `generation`, or
    /// an answer moved the payment elsewhere than to `reviewed`, the destination shown at the swipe. What is shown now gets its
    /// own swipe, so this one is reset.
    func ensurePaysReviewed(_ reviewed: PaykitDestination?, of generation: UUID) throws {
        guard sendStateGeneration == generation, isPaid(at: reviewed) else { throw CancellationError() }
    }

    /// What the send holds of the ways to pay in bitcoin, decoded.
    private struct ContactDetails {
        var onchain: OnChainInvoice?
        var bolt11: LightningInvoice?
        var lnurl: LnurlPayData?
        /// What the contact lists for `lnurl`.
        var lnurlPayload: String?
    }

    /// The details the send holds, with those the contact replaced by others exchanged for them. When it offers none of them
    /// any more, all it offers now.
    private func decodedDetails(
        of offered: [PaykitDestination], amountSats: UInt64, decodeInvoice: (String) async throws -> BitkitCore.Scanner
    ) async throws -> ContactDetails {
        let shownLnurl = contactLnurlPayload ?? paykitDestination(for: .lnurl)?.payload
        func isOffered(_ kind: PaykitDestinationKind) -> Bool {
            let shown = kind == .lnurl ? shownLnurl : paykitDestination(for: kind)?.payload
            return offered.contains { $0.kind == kind && $0.payload == shown }
        }
        var details = ContactDetails(
            onchain: scannedOnchainInvoice, bolt11: scannedLightningInvoice, lnurl: lnurlPayData, lnurlPayload: shownLnurl
        )
        var replaced: Set<PaykitDestinationKind> = []
        if details.onchain != nil, !isOffered(.onchain) {
            details.onchain = nil
            replaced.insert(.onchain)
        }
        if details.bolt11 != nil, !isOffered(.bolt11) {
            details.bolt11 = nil
            replaced.insert(.bolt11)
        }
        // An LNURL that only refuses the amount stays, as its limits are what the user is told.
        if details.lnurl?.accepts(amountSats: amountSats) == true, !isOffered(.lnurl) {
            details.lnurl = nil
            details.lnurlPayload = nil
            replaced.insert(.lnurl)
        }
        // An invoice can be replaced by an LNURL, or the other way round.
        if !replaced.isDisjoint(with: [.bolt11, .lnurl]) {
            replaced.formUnion([.bolt11, .lnurl])
        }
        let holdsNone = details.onchain == nil && details.bolt11 == nil && details.lnurl == nil
        for destination in offered {
            guard let kind = destination.kind, holdsNone || replaced.contains(kind) else { continue }
            switch try await decodeInvoice(destination.value) {
            case let .onChain(invoice): details.onchain = details.onchain ?? invoice
            case let .lightning(invoice): details.bolt11 = details.bolt11 ?? invoice
            case let .lnurlPay(data) where details.lnurl == nil:
                details.lnurl = data
                details.lnurlPayload = destination.payload
            default: break
            }
        }
        return details
    }

    /// Shows `details`, paid from the source picked, or from the other one when they leave that nothing to pay. A route
    /// through a service was quoted for one address, so it is dropped once the ways to pay are others.
    private func show(_ details: ContactDetails, of context: ContactPaymentContext, hwSend: HwSendCoordinator?) {
        if let previous = paykitRoute,
           var route = PaykitRouteService.routeUi(for: context, canRouteThroughSpark: previous.offersSparkLeg),
           route.endpoints != previous.endpoints
        {
            route.lnurl = details.lnurl
            paykitRoute = route
        }
        if let swap = paykitSwapRoute, context.destination(.onchain, value: swap.endpoint.value) == nil {
            paykitSwapRoute = context.destination(.onchain).map {
                PaykitSwapRoute(endpoint: BitkitCore.PaykitEndpoint(methodId: $0.endpoint, value: $0.value))
            }
        }
        scannedOnchainInvoice = details.onchain
        scannedLightningInvoice = details.bolt11
        lnurlPayData = details.lnurl
        contactLnurlPayload = details.lnurlPayload
        let paysOnchainFromSpending = paykitSwapRoute != nil || paykitRoute?.offersSparkLeg == true
        let hasLightning = details.bolt11 != nil || details.lnurl != nil
        if selectedWalletToPayFrom == .lightning, !hasLightning, !paysOnchainFromSpending, details.onchain != nil {
            selectedWalletToPayFrom = .onchain
        } else if selectedWalletToPayFrom == .onchain, details.onchain == nil, hasLightning {
            hwSend?.selectWallet(nil)
            selectedWalletToPayFrom = .lightning
        }
    }
}

private extension [PaykitDestination] {
    /// Without the other LNURLs, so the payment asks the one the review shows for its invoice. All of them when it isn't
    /// listed for this amount.
    func namingLnurl(_ payload: String?) -> [PaykitDestination] {
        guard contains(where: { $0.kind == .lnurl && $0.payload == payload }) else { return self }
        return filter { $0.kind != .lnurl || $0.payload == payload }
    }
}
