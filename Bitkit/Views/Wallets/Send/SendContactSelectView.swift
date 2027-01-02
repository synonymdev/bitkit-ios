import SwiftUI

struct SendContactSelectView: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(HwWalletManager.self) private var hwWalletManager

    @Binding var navigationPath: [SendRoute]
    let hwSend: HwSendCoordinator
    /// The picker visit on top of this send, or nil when the picker is not the top screen.
    /// A contact that resolves after its visit ended opens no payment.
    var currentVisit: () -> Int? = { 0 }
    /// Lets the sheet release the previous pick's context before this pick claims its own.
    var onBeforeClaim: () -> Void = {}
    /// Reports the context this picker claimed, so the sheet can release it when the user comes back.
    var onContextClaimed: (UUID) -> Void = { _ in }
    @State private var selectedContactKey: String?
    @State private var lookup: Task<PaykitContactPayment, Error>?

    private var contacts: [PubkyContact] {
        contactsManager.contacts.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("wallet__recipient_contact"), showBackButton: true)

            if contacts.isEmpty {
                Spacer()
                BodyMText(t("slashtags__contacts_no_found"), textColor: .white64)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        CaptionMText(t("contacts__nav_title").localizedUppercase, textColor: .white64)
                            .padding(.bottom, 16)

                        CustomDivider()

                        ForEach(contacts) { contact in
                            PubkyContactRow(
                                contact: contact,
                                verticalPadding: 24,
                                isLoading: selectedContactKey == contact.publicKey
                            ) {
                                Task {
                                    await pay(contact)
                                }
                            }
                            .disabled(selectedContactKey != nil)
                            .accessibilityIdentifier("SendContact-\(contact.publicKey)")
                        }
                    }
                }
            }
        }
        .navigationBarHidden(true)
        .padding(.horizontal, 16)
        .sheetBackground()
        .onDisappear { lookup?.cancel() }
    }

    private func pay(_ contact: PubkyContact) async {
        guard selectedContactKey == nil else { return }
        let presentationID = sheets.activeSheetConfiguration?.presentationID
        let isCurrent = PaymentNavigationHelper.contactPickCheck(app: app, sheets: sheets, visit: currentVisit)
        selectedContactKey = contact.publicKey
        defer {
            selectedContactKey = nil
            lookup = nil
        }

        do {
            // A hardware wallet's own Send only offers what it can pay
            let includesUsdt = settings.isUsdtEnabled && !hwSend.isActive
            guard let (payment, payAgain) = try await PaymentNavigationHelper.askingToPayAgain(in: app, isCurrent: isCurrent, { agreed in
                let lookup = Task {
                    try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: includesUsdt, agreed: agreed)
                }
                self.lookup = lookup
                return try await lookup.value
            }) else { return }
            switch payment {
            case let .open(destinations):
                _ = await openContactPayment(
                    publicKey: contact.publicKey, destinations: destinations, payAgain: payAgain, presentationID: presentationID,
                    isCurrent: isCurrent
                )
            case let .failure(messageKey):
                PaymentNavigationHelper.tellContactNotOpened(.warning, t(messageKey), in: app)
            case .earlierOpen:
                return
            }
        } catch is CancellationError {
            // The user left the picker.
            return
        } catch {
            Logger.error("Failed to pay contact \(PubkyPublicKeyFormat.redacted(contact.publicKey)): \(error)", context: "SendContactSelectView")
            if isCurrent(), !app.showWalletPaused(error), let description = PaymentNavigationHelper.contactPaymentErrorDescription(error) {
                PaymentNavigationHelper.tellContactNotOpened(.error, description, in: app)
            }
        }
    }

    @MainActor
    private func openContactPayment(
        publicKey: String,
        destinations: [PaykitDestination],
        payAgain: PaykitPayAgainConsent?,
        presentationID: UUID?,
        isCurrent: () -> Bool
    ) async -> Bool {
        guard let presentationID, currentVisit() != nil else { return false }
        var contactPaymentContext = ContactPaymentContext(publicKey: publicKey, destinations: destinations)
        contactPaymentContext.payAgain = payAgain
        onBeforeClaim()
        guard app.claimContactPaymentContext(contactPaymentContext) else { return false }
        onContextClaimed(contactPaymentContext.id)

        do {
            try await app.handleScannedData(
                PaykitDestination.paymentRequest(from: destinations),
                claimedContactPaymentContext: contactPaymentContext,
                scope: hwSend.isActive ? .onchainPayments : .unrestricted,
                alternativeOnchainBalanceSats: hwWalletManager.maximumFundingBalanceSats,
                sendPresentationID: presentationID,
                isCurrentScan: isCurrent
            )
        } catch is CancellationError {
            if app.ownsContactPaymentContext(contactPaymentContext) {
                app.resetSendState(ownerID: presentationID)
            }
            return false
        } catch {
            guard app.ownsContactPaymentContext(contactPaymentContext) else { return false }
            app.resetSendState(ownerID: presentationID)
            Logger.warn("Failed to decode contact payment request: \(error)", context: "SendContactSelectView")
            guard isCurrent() else { return false }
            PaymentNavigationHelper.tellContactUnread(error, in: app)
            return false
        }

        guard sheets.activeSheetConfiguration?.presentationID == presentationID,
              app.ownsContactPaymentContext(contactPaymentContext) else { return false }
        guard isCurrent(),
              let route = PaymentNavigationHelper.contactPaymentRoute(app: app, currency: currency, settings: settings)
        else {
            app.resetSendState(ownerID: presentationID)
            return false
        }

        wallet.clearAmountForNewRecipient()
        navigationPath.append(route)
        return true
    }
}
