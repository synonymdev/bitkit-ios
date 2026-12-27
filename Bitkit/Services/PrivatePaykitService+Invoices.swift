import BitkitCore
import Foundation
import UIKit

// MARK: - Invoice Rotation

extension PrivatePaykitService {
    func currentOrRotatedInvoice(
        for publicKey: String,
        wallet: WalletViewModel,
        forceRefresh: Bool = false
    ) async throws -> StoredInvoice {
        return try await profileAdmission.withOperation {
            if !forceRefresh, let invoice = await reusablePrivateInvoice(for: publicKey) {
                return invoice
            }

            let bolt11 = try await createVariableInvoice(wallet)
            guard case let .lightning(decodedInvoice) = try await decode(invoice: bolt11) else {
                throw PublicPaykitError.invalidPayload
            }
            guard PublicPaykitService.hasLightningRouteHints(bolt11: bolt11) else {
                throw PrivatePaykitError.routeHintsUnavailable
            }

            let invoice = StoredInvoice(
                bolt11: bolt11,
                paymentHash: decodedInvoice.paymentHash.hex,
                expiresAt: Double(decodedInvoice.timestampSeconds + decodedInvoice.expirySeconds)
            )
            try profileAdmission.checkCurrent()
            setLocalInvoice(invoice, publicKey: publicKey)
            persistState()
            return invoice
        }
    }

    func rememberReceivedInvoicePaymentHash(_ paymentHash: String, publicKey: String) {
        do {
            return try profileAdmission.withSynchronousOperation {
                guard !paymentHash.isEmpty else { return }

                var contactState = state.contacts[publicKey, default: ContactState()]
                guard !contactState.receivedInvoicePaymentHashes.contains(paymentHash) else { return }

                contactState.receivedInvoicePaymentHashes.append(paymentHash)
                if contactState.receivedInvoicePaymentHashes.count > Self.maxReceivedInvoicePaymentHashesPerContact {
                    contactState.receivedInvoicePaymentHashes = Array(
                        contactState.receivedInvoicePaymentHashes.suffix(Self.maxReceivedInvoicePaymentHashesPerContact)
                    )
                }
                state.contacts[publicKey] = contactState
                persistState()
            }
        } catch {
            Logger.debug("Private invoice attribution stopped: \(error)", context: "PrivatePaykit")
        }
    }

    func reusablePrivateInvoice(for publicKey: String) async -> StoredInvoice? {
        guard let invoice = localInvoice(for: publicKey),
              invoice.expiresAt > Date().timeIntervalSince1970 + Self.invoiceRefreshBufferSeconds,
              await !isReceivedInvoiceSettled(paymentHash: invoice.paymentHash),
              case let .lightning(decodedInvoice) = try? await decode(invoice: invoice.bolt11),
              !decodedInvoice.isExpired,
              decodedInvoice.amountSatoshis == 0,
              PublicPaykitService.hasLightningRouteHints(bolt11: invoice.bolt11)
        else {
            return nil
        }

        return invoice
    }

    func paymentHash(forBolt11 bolt11: String) async -> String? {
        guard case let .lightning(decodedInvoice) = try? await decode(invoice: bolt11) else {
            return nil
        }

        return decodedInvoice.paymentHash.hex
    }

    /// Whether this wallet already tried to pay `paymentHash`, or nil when the node or Spark could not list its payments.
    func hasAttemptedOutboundBolt11Payment(paymentHash: String) async -> Bool? {
        guard let attempted = try? await attemptedOutboundBolt11PaymentHashes() else { return nil }
        return attempted.contains(paymentHash)
    }

    @MainActor
    func walletHasUsableChannels(_ wallet: WalletViewModel) -> Bool {
        wallet.canReceiveLightning
    }

    @MainActor
    func canPublishPrivateEndpoints(wallet: WalletViewModel) async -> Bool {
        await privateEndpointPublicationUnavailabilityReason(wallet: wallet) == nil
    }

    @MainActor
    func privateEndpointPublicationUnavailabilityReason(wallet: WalletViewModel) async -> String? {
        do {
            return try await privateEndpointPublicationUnavailabilityReason(wallet: wallet, priority: .ordered)
        } catch {
            return "the Pubky session is not active"
        }
    }

    @MainActor
    func privateEndpointPublicationUnavailabilityReason(
        wallet: WalletViewModel, priority: PaykitSdkOperationLock.Priority
    ) async throws -> String? {
        guard (try? profileAdmission.snapshot()) != nil else { return "profile recovery is pending" }
        guard PaykitFeatureFlags.isUIEnabled else { return "Paykit UI is disabled" }
        guard UserDefaults.standard.bool(forKey: Self.publishingEnabledKey) else { return "private publication is disabled" }
        guard UIApplication.shared.applicationState == .active else { return "the app is not active" }
        guard wallet.walletExists == true else { return "the wallet is unavailable" }
        guard wallet.nodeLifecycleState == .running || PublicPaykitService.isOnchainPaymentOptionEnabled() && wallet.isSavingsOpen else {
            return "neither the Lightning node nor savings are running"
        }
        guard let ownPublicKey = try await PubkyService.currentPublicKey(priority: priority) else { return "the Pubky session is not active" }
        guard PubkyProfileManager.hasLocalSecretKey(for: ownPublicKey) else { return "the local Pubky secret key is unavailable" }

        return nil
    }

    @MainActor
    func createVariableInvoice(_ wallet: WalletViewModel) async throws -> String {
        try await wallet.createInvoice(amountSats: nil, note: "", isPaykitEndpoint: true)
    }

    func settledPrivateInvoicePaymentHashes() async -> [String] {
        let settledHashes = await receivedSettledPaymentHashes()
        return state.contacts.values.compactMap(\.localInvoice)
            .map(\.paymentHash)
            .filter(settledHashes.contains)
    }

    func isReceivedInvoiceSettled(paymentHash: String) async -> Bool {
        await receivedSettledPaymentHashes().contains(paymentHash)
    }

    func receivedSettledPaymentHashes() async -> Set<String> {
        let payments = await LightningService.shared.listPayments() ?? []
        let ldkHashes = payments.compactMap { payment -> String? in
            guard payment.direction == .inbound,
                  payment.status == .succeeded,
                  case .bolt11 = payment.kind
            else { return nil }

            return payment.id
        }
        let railHashes = await ((try? LightningService.shared.channelFreeRailPayments()) ?? [])
            .filter { $0.direction == .inbound && $0.status == .succeeded }
            .map(\.paymentHash)
        return Set(ldkHashes + railHashes)
    }

    /// Throws when the node or Spark could not list its payments, so a payment either may have attempted isn't read as
    /// never tried.
    func attemptedOutboundBolt11PaymentHashes() async throws -> Set<String> {
        guard let payments = await LightningService.shared.nodePayments() else { throw AppError(serviceError: .nodeNotSetup) }
        let ldkHashes = payments.compactMap { payment -> String? in
            guard payment.direction == .outbound,
                  payment.status != .failed,
                  case .bolt11 = payment.kind
            else { return nil }

            return payment.id
        }
        let railHashes = try await LightningService.shared.channelFreeRailPayments()
            .filter { $0.direction == .outbound && $0.status != .failed }
            .map(\.paymentHash)
        return Set(ldkHashes + railHashes)
    }

    func localInvoice(for publicKey: String) -> StoredInvoice? {
        state.contacts[publicKey]?.localInvoice
    }

    private func setLocalInvoice(_ invoice: StoredInvoice, publicKey: String) {
        var contactState = state.contacts[publicKey, default: ContactState()]
        contactState.localInvoice = invoice
        state.contacts[publicKey] = contactState
    }
}
