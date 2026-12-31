import SwiftUI

struct ReceiveQr: View {
    @AppStorage(PaykitFeatureFlags.uiEnabledKey) private var isPaykitUIEnabled = PaykitFeatureFlags.uiEnabledByDefault

    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var wallet: WalletViewModel
    @EnvironmentObject private var tagManager: TagManager
    @Environment(UsdtWalletManager.self) private var usdt
    @Environment(HwWalletManager.self) private var hwWalletManager
    @Environment(PaykitPaymentRequestManager.self) private var paymentRequests
    @ObservedObject private var onchain = OnchainReadinessSource.shared
    @Binding var navigationPath: [ReceiveRoute]
    let tab: ReceiveTab?
    let hardwareWalletId: String?
    let presentationIsReady: Bool
    let onUsdtSelectionChange: ((Bool) -> Void)?

    @State private var needsInvoiceRefresh = true
    @State private var hasUnpublishedDraftTags = false
    @State private var invoiceRefreshFailed = false
    @State private var refreshAttempt = 0
    @State private var selectedTab: ReceiveTab
    @State private var showDetails = false
    @State private var hasAppliedDefaultTab = false
    @State private var hasUserSelectedTab = false
    @State private var hardwareAddress: HwReceiveAddress?
    @State private var hardwareAddressLoadFailed = false
    @State private var isLoadingHardwareAddress = false
    @State private var isVerifyingHardwareAddress = false
    @State private var passphraseRequest: HardwareVerificationRequest?
    @State private var isPassphraseSheetVisible = false
    @State private var isVerifyingPassphrase = false
    @State private var verifyTask: Task<Void, Never>?
    @State private var passphraseTask: Task<Void, Never>?
    @State private var engagedSession = HwEngagedSession()
    @State private var nearbyAdvertiser = NearbyPaymentAdvertiser()
    /// Whether the QR page is on screen. The view stays mounted as the navigation root while Edit or another route is
    /// pushed, and still sees app and request changes then.
    @State private var isShown = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(TrezorManager.self) private var trezorManager
    @Environment(\.isCoveredByOfflineSheet) private var isCoveredByOfflineSheet

    init(
        navigationPath: Binding<[ReceiveRoute]>,
        tab: ReceiveTab? = nil,
        hardwareWalletId: String? = nil,
        presentationIsReady: Bool,
        onUsdtSelectionChange: ((Bool) -> Void)? = nil
    ) {
        _navigationPath = navigationPath
        self.tab = tab
        self.hardwareWalletId = hardwareWalletId
        self.presentationIsReady = presentationIsReady
        self.onUsdtSelectionChange = onUsdtSelectionChange

        // Default to unified tab if available, otherwise use provided tab or savings
        let defaultTab: ReceiveTab = if tab != nil {
            tab!
        } else {
            // We'll set this in onAppear since we need access to wallet.channelCount
            .savings
        }
        _selectedTab = State(initialValue: defaultTab)
        _hasAppliedDefaultTab = State(initialValue: tab != nil)
    }

    enum ReceiveTab: CaseIterable, CustomStringConvertible {
        case savings, unified, spending, hardware, usdt

        var description: String {
            switch self {
            case .savings:
                return t("lightning__savings")
            case .unified:
                return "Auto"
            case .spending:
                return t("lightning__spending")
            case .usdt:
                return "USDT"
            case .hardware:
                return t("hardware__receive_tab_hardware")
            }
        }
    }

    private var availableTabItems: [TabItem<ReceiveTab>] {
        Self.visibleTabs(
            hasHardwareWallet: selectedHardwareWalletId != nil,
            canReceiveLightning: canShowUnifiedReceive,
            isUsdtEnabled: settings.isUsdtEnabled
        ).map { $0 == .hardware ? TabItem(.hardware, label: selectedHardwareWallet?.vendor.modelName) : TabItem($0) }
    }

    /// Auto and Spending hide when Lightning stops receiving with no invoice change, as when Spark disconnects, so their
    /// selection goes to Savings.
    static func tab(_ selected: ReceiveTab, canShowUnifiedReceive: Bool) -> ReceiveTab {
        !canShowUnifiedReceive && (selected == .unified || selected == .spending) ? .savings : selected
    }

    /// The receive tabs in order. Without a Lightning invoice, from a usable Spark wallet or channel, Auto and Spending hide.
    static func visibleTabs(hasHardwareWallet: Bool, canReceiveLightning: Bool, isUsdtEnabled: Bool) -> [ReceiveTab] {
        var tabs: [ReceiveTab] = hasHardwareWallet ? [.hardware, .savings] : [.savings]
        if canReceiveLightning {
            tabs += [.unified, .spending]
        }
        if isUsdtEnabled {
            tabs.append(.usdt)
        }
        return tabs
    }

    private var selectedHardwareWallet: HwWallet? {
        guard let walletId = selectedHardwareWalletId else { return nil }
        return hwWalletManager.wallets.first { $0.id == walletId }
    }

    private var selectedHardwareWalletId: String? {
        if let hardwareWalletId {
            return hardwareWalletId
        }
        guard hwWalletManager.wallets.count == 1 else { return nil }
        return hwWalletManager.wallets.first?.id
    }

    private var displayedHardwareAddress: HwReceiveAddress? {
        guard let walletId = selectedHardwareWalletId else { return nil }
        return hwWalletManager.watcherReceiveAddress(walletId: walletId) ?? hardwareAddress
    }

    private var canShowUnifiedReceive: Bool {
        guard let requestSource, requestSource.hasLightning else { return false }
        return wallet.canCreateReceiveLightningInvoice || wallet.hasCoherentReceiveInvoice
    }

    struct HardwareVerificationRequest: Equatable {
        let walletId: String
        let address: HwReceiveAddress

        @MainActor
        func resumeAfterReconnect(
            using session: HwEngagedSession,
            context: () -> (prompt: Self?, visible: Self?),
            reconnect: () async throws -> Void,
            retry: (Self) async -> Void,
            onFailure: (Error) -> Void
        ) async {
            func stillOwnsPrompt() -> Bool {
                guard !Task.isCancelled else { return false }
                let (prompt, visible) = context()
                return prompt == self && visible == self
            }

            do {
                try await session.perform(walletId: walletId) {
                    try await reconnect()
                    guard stillOwnsPrompt() else { return }
                    await retry(self)
                }
            } catch is CancellationError {
                return
            } catch {
                guard stillOwnsPrompt() else { return }
                onFailure(error)
            }
        }
    }

    private var currentHardwareVerification: HardwareVerificationRequest? {
        guard selectedTab == .hardware, let walletId = selectedHardwareWalletId, let address = displayedHardwareAddress else {
            return nil
        }
        return HardwareVerificationRequest(walletId: walletId, address: address)
    }

    private var isPassphrasePromptCoveringPager: Bool {
        passphraseRequest != nil || isPassphraseSheetVisible
    }

    private var selectedTabBinding: Binding<ReceiveTab> {
        Binding(
            get: { selectedTab },
            set: { newTab in
                // Keep the address being verified selected through keyboard presentation and dismissal.
                guard !isPassphrasePromptCoveringPager else { return }
                selectedTab = newTab
                hasUserSelectedTab = true
                hasAppliedDefaultTab = true
                onUsdtSelectionChange?(newTab == .usdt)
            }
        )
    }

    /// A page of the receive `TabView`. The wrap pages sit before the first and after the last tab, so a swipe past
    /// either end pages on and then selects the tab at the other end. They are hidden from accessibility, so their
    /// copies of the end tab's buttons never match an identifier lookup.
    private enum ReceivePage: Hashable {
        case tab(ReceiveTab)
        case wrapToLast
        case wrapToFirst
    }

    private var pageSelection: Binding<ReceivePage> {
        Binding(
            get: { .tab(selectedTab) },
            set: { page in
                let tabs = availableTabItems.map(\.tab)
                switch page {
                case let .tab(tab):
                    selectedTabBinding.wrappedValue = tab
                case .wrapToLast:
                    if let last = tabs.last {
                        selectedTabBinding.wrappedValue = last
                    }
                case .wrapToFirst:
                    if let first = tabs.first {
                        selectedTabBinding.wrappedValue = first
                    }
                }
            }
        )
    }

    var body: some View {
        if selectedTab == .usdt, !settings.isUsdtEnabled {
            UsdtIntroContent(isEnablePrompt: true, onDecline: { selectedTabBinding.wrappedValue = .savings },
                             onEnable: { settings.usdtPreference = .enabled })
        } else if selectedTab == .usdt {
            UsdtReceiveView(tabs: availableTabItems, onSelectTab: { selectedTabBinding.wrappedValue = $0 }, contactAction: paymentRequestAction)
        } else {
            bitcoinContent
        }
    }

    private var bitcoinContent: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("wallet__receive_bitcoin"), action: paymentRequestAction)
                .padding(.horizontal, 16)
                .padding(.bottom, UIScreen.main.isSmall ? -16 : 0)

            SegmentedControl(selectedTab: selectedTabBinding, tabItems: availableTabItems)
                .padding(.bottom, 16)
                .padding(.horizontal, 16)

            VStack(spacing: 0) {
                TabView(selection: pageSelection) {
                    if let last = availableTabItems.last?.tab {
                        wrapPage(showing: last, tag: .wrapToLast)
                    }

                    if selectedHardwareWalletId != nil {
                        tabContent(for: .hardware)
                    }

                    tabContent(for: .savings)

                    if canShowUnifiedReceive {
                        tabContent(for: .unified)
                        tabContent(for: .spending)
                    }
                    if settings.isUsdtEnabled {
                        Color.clear.tag(ReceivePage.tab(.usdt))
                    }

                    if let first = availableTabItems.first?.tab {
                        wrapPage(showing: first, tag: .wrapToFirst)
                    }
                }
                .tabViewStyle(PageTabViewStyle(indexDisplayMode: .never))
                .indexViewStyle(PageIndexViewStyle(backgroundDisplayMode: .always))

                Spacer()

                Group {
                    if showDetails {
                        VStack(spacing: 16) {
                            if selectedTab == .hardware {
                                CustomButton(
                                    title: t("hardware__verify_address"),
                                    variant: .secondary,
                                    isDisabled: displayedHardwareAddress == nil,
                                    isLoading: isVerifyingHardwareAddress,
                                    shouldExpand: true
                                ) {
                                    startHardwareAddressVerification()
                                }
                                .accessibilityIdentifier("HardwareVerifyAddress")
                            }

                            CustomButton(
                                title: t("wallet__receive_show_qr"),
                                icon: Image("qr")
                                    .resizable()
                                    .frame(width: 16, height: 16)
                                    .foregroundColor(.textPrimary)
                            ) {
                                showDetails.toggle()
                            }
                            .accessibilityIdentifier("QRCode")
                        }
                    } else {
                        CustomButton(
                            title: t("common__show_details"),
                            isDisabled: selectedTab == .hardware && displayedHardwareAddress == nil
                        ) {
                            showDetails.toggle()
                        }
                        .accessibilityIdentifier("ShowDetails")
                    }
                }
                .padding(.horizontal, 16)
            }
            .onChange(of: selectedTab) { _, newTab in
                showDetails = false
                if newTab == .hardware {
                    Task { await loadHardwareAddress() }
                } else {
                    verifyTask?.cancel()
                    verifyTask = nil
                    engagedSession.release(through: hwWalletManager)
                }
            }
            .onAppear {
                applyDefaultTabIfNeeded()
            }
        }
        .navigationBarHidden(true)
        .sheetBackground()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ReceiveScreen")
        .onAppear {
            isShown = true
            updateNearbyAdvertising()
        }
        .onChange(of: nearbyRequest) { updateNearbyAdvertising() }
        .onChange(of: scenePhase) { updateNearbyAdvertising() }
        .onChange(of: isQrCovered) { updateNearbyAdvertising() }
        .onDisappear {
            isShown = false
            nearbyAdvertiser.stop()
        }
        .sheet(isPresented: passphrasePromptBinding, onDismiss: { isPassphraseSheetVisible = false }) {
            HwPassphrasePromptSheet(
                isVerifying: isVerifyingPassphrase,
                onSubmit: reconnectWithPassphrase,
                onCancel: dismissPassphrase
            )
            .onAppear { isPassphraseSheetVisible = true }
        }
        .task(id: selectedHardwareWalletId) {
            if selectedTab == .hardware {
                await loadHardwareAddress()
            }
        }
        .onChange(of: selectedHardwareWalletId) {
            abandonHardwareVerification()
        }
        .onChange(of: displayedHardwareAddress) { previousAddress, _ in
            guard previousAddress != nil else { return }
            abandonHardwareVerification()
        }
        .task(id: drawnOnchainAddress) {
            guard let address = drawnOnchainAddress else { return }
            let hold = onchain.requests.holdScan(.receive)
            defer { onchain.requests.releaseScan(hold) }
            await onchain.watchShownAddress(address) {
                app.presentOnchainReceived(txid: nil, sats: $0)
                // Not in this task, which ends with the address
                Task { await wallet.refreshReceiveRequest(ifPaid: [address]) }
            }
            // The scan is held back as long as the address is drawn, also when there is nothing to watch
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
            }
        }
        .onChange(of: isShown && wallet.isWaitingForReceiveAddress, initial: true) { _, isWaiting in
            if isWaiting {
                onchain.requests.somebodyWaits()
            }
        }
        .onChange(of: onchain.current) { previous, current in
            // Gives the address without a tap once it can be handed out
            if wallet.isWaitingForReceiveAddress || wallet.isReceiveAddressTold, Self.mayBringAddress(from: previous, to: current) {
                refreshAttempt += 1
            }
        }
        .keepsScreenAwake(isShown && wallet.isWaitingForReceiveAddress && addressWaitState == .loading)
        .task(id: refreshTrigger) {
            guard let refreshTrigger else { return }
            await refreshBip21(for: refreshTrigger)
        }
        .onChange(of: wallet.bolt11) { _, bolt11 in
            // Without a Lightning invoice the Auto and Spending tabs hide, so their selection goes to Savings.
            if bolt11.isEmpty && !wallet.canCreateReceiveLightningInvoice && (selectedTab == .unified || selectedTab == .spending) {
                selectedTab = .savings
            }

            applyDefaultTabIfNeeded()
        }
        .onChange(of: canShowUnifiedReceive, initial: true) { _, canShow in
            selectedTab = Self.tab(selectedTab, canShowUnifiedReceive: canShow)
        }
        .onDisappear {
            verifyTask?.cancel()
            verifyTask = nil
            passphraseTask?.cancel()
            passphraseTask = nil
            passphraseRequest = nil
            engagedSession.release(through: hwWalletManager)
        }
    }

    private func applyDefaultTabIfNeeded() {
        guard tab == nil, !hasAppliedDefaultTab, !hasUserSelectedTab, canShowUnifiedReceive else {
            return
        }

        selectedTab = .unified
        hasAppliedDefaultTab = true
    }

    /// Whether an account may hand out an address now that could not before: a scan, an import or a sync that was owed
    /// ended, the index of a backup was decided, or the wallet was opened, or a restored one is complete.
    static func mayBringAddress(from previous: OnchainReadiness, to current: OnchainReadiness) -> Bool {
        (previous.scanOwed && !current.scanOwed) || (previous.importOwed && !current.importOwed) || (previous.scanRunning && !current.scanRunning)
            || (previous.syncOwed && !current.syncOwed) || (previous.isAddressUndecided && !current.isAddressUndecided) ||
            (!previous.isOpen && current.isOpen)
            || (previous.state != .ready && current.state == .ready)
    }

    private var paymentRequestAction: AnyView? {
        guard PaykitFeatureFlags.isUIAvailable,
              isPaykitUIEnabled,
              !paymentRequests.eligibleTargets.isEmpty
        else { return nil }

        return AnyView(
            Button {
                navigationPath.append(.paymentRequestRecipient(ReceiveSheet.defaultPaymentRequestDraft))
            } label: {
                Image("users")
                    .resizable()
                    .scaledToFit()
                    .foregroundColor(.textPrimary)
                    .frame(width: 24, height: 24)
            }
            .accessibilityLabel(t("wallet__payment_request_request_payment"))
            .accessibilityIdentifier("ReceiveRequestPayment")
        )
    }

    @ViewBuilder
    private func wrapPage(showing tab: ReceiveTab, tag: ReceivePage) -> some View {
        if tab == .usdt {
            Color.clear.tag(tag)
        } else {
            tabContent(for: tab, tag: tag)
                .accessibilityHidden(true)
        }
    }

    private func tabContent(for tab: ReceiveTab, tag: ReceivePage? = nil) -> some View {
        VStack(spacing: 0) {
            if isOpeningRequest && tab != .hardware {
                if invoiceRefreshFailed {
                    VStack(spacing: 16) {
                        BodyMText(t("wallet__refresh_error_msg"), textColor: .textSecondary)
                            .multilineTextAlignment(.center)
                        CustomButton(title: t("common__try_again"), variant: .tertiary) {
                            refreshAttempt += 1
                        }
                        .accessibilityIdentifier("ReceiveInvoiceRetry")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    pendingQrArea(for: tab, uri: tab == .savings ? wallet.savedOnchainRequest : nil)
                }
            } else if receiveUnavailable(for: tab) {
                receiveRefreshStatus(for: tab)
            } else if tab == .savings, wallet.isWaitingForReceiveAddress {
                addressWait
            } else if showDetails {
                detailsContent(for: tab)
            } else {
                qrContent(for: tab)
            }

            Spacer()
        }
        .padding(.horizontal)
        .tag(tag ?? .tab(tab))
    }

    /// In place of an on-chain address the wallet cannot give yet.
    private var addressWait: some View {
        VStack(spacing: 16) {
            switch addressWaitState {
            case .loading:
                BodyMText(t("wallet__onchain_keep_open"), textColor: .textSecondary)
                    .multilineTextAlignment(.center)
                pendingQrArea(for: .savings)
            case let .failed(text):
                BodyMText(text, textColor: .textSecondary)
                    .multilineTextAlignment(.center)
                CustomButton(title: t("common__try_again"), variant: .tertiary) {
                    await onchain.requests.retry()
                    refreshAttempt += 1
                }
                .accessibilityIdentifier("ReceiveAddressRetry")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ReceiveAddressWait")
    }

    private var addressWaitState: OnchainReadiness.AddressWait {
        onchain.current.addressWait(isUnreadable: wallet.missingReceiveAddress == .unreadable)
    }

    /// The on-chain address somebody may pay from this screen now, nil when none is drawn.
    static func drawnOnchainAddress(
        _ address: String, tab: ReceiveTab, isShown: Bool, isCovered: Bool, isActive: Bool, showsRequest: Bool, isWaiting: Bool
    ) -> String? {
        guard isShown, !isCovered, isActive, showsRequest, !isWaiting, !address.isEmpty, tab == .savings || tab == .unified else { return nil }
        return address
    }

    private var drawnOnchainAddress: String? {
        Self.drawnOnchainAddress(
            wallet.onchainAddress, tab: selectedTab, isShown: isShown, isCovered: isQrCovered, isActive: scenePhase == .active,
            showsRequest: Self.showsRequest(needsInvoiceRefresh: isOpeningRequest, isReceiveUnavailable: receiveUnavailable(for: selectedTab))
                || selectedTab == .savings && isOpeningRequest && !invoiceRefreshFailed && wallet.savedOnchainRequest != nil,
            isWaiting: wallet.isWaitingForReceiveAddress
        )
    }

    @ViewBuilder
    func qrContent(for tab: ReceiveTab) -> some View {
        if tab == .hardware {
            if let hardwareAddress = displayedHardwareAddress {
                let uri = Bip21Utils.hardwareInvoice(
                    address: hardwareAddress.address,
                    amountSats: wallet.invoiceAmountSats,
                    message: wallet.invoiceNote
                )
                QrArea(
                    uri: uri,
                    imageAsset: "btc-circle-blue",
                    accentColor: .blueAccent,
                    copyValue: uri.contains("?") ? uri : hardwareAddress.address,
                    showsTapToPay: nearbyAdvertiser.isAdvertising,
                    onEdit: { navigationPath.append(.edit(tab: .hardware, onchainOnly: true)) }
                )
            } else if hardwareAddressLoadFailed {
                VStack(spacing: 16) {
                    BodyMText(t("hardware__receive_address_error"), textColor: .textSecondary)
                        .multilineTextAlignment(.center)
                    CustomButton(title: t("common__try_again"), variant: .tertiary) {
                        await loadHardwareAddress()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoadingHardwareAddress {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            let config = qrConfig(for: tab)

            if !config.uri.isEmpty {
                QrArea(
                    uri: config.uri,
                    imageAsset: config.imageAsset,
                    accentColor: config.accentColor,
                    showsTapToPay: nearbyAdvertiser.isAdvertising,
                    onEdit: editRoute(for: tab).map { route in
                        { navigationPath.append(route) }
                    }
                )
                .id(config.uri)
            } else {
                ProgressView()
            }
        }
    }

    /// The request offered to nearby phones over Bluetooth, or nil when nothing should be advertised. Only a request
    /// the payer can check on screen is offered: none while the connection-issues screen covers Receive or the page
    /// shows a spinner, Retry or an error in its place, and none for a tab that is hidden but not yet left.
    private var nearbyRequest: String? {
        guard settings.enableNearbyPayments,
              Self.tab(selectedTab, canShowUnifiedReceive: canShowUnifiedReceive) == selectedTab,
              !isCoveredByOfflineSheet else { return nil }
        switch selectedTab {
        case .usdt:
            return nil
        case .hardware:
            guard let address = displayedHardwareAddress?.address else { return nil }
            return NearbyPaymentUri.from(Bip21Utils.hardwareInvoice(
                address: address,
                amountSats: wallet.invoiceAmountSats,
                message: wallet.invoiceNote
            ))
        default:
            guard Self.showsRequest(
                needsInvoiceRefresh: isOpeningRequest,
                isReceiveUnavailable: receiveUnavailable(for: selectedTab)
            ), selectedTab != .savings || !wallet.isWaitingForReceiveAddress else { return nil }
            return NearbyPaymentUri.from(qrConfig(for: selectedTab).uri)
        }
    }

    /// Whether a Savings, Spending or Unified page shows its request, as `tabContent` decides: a page waiting for
    /// its first refresh shows a spinner or Retry, and an updating or failed invoice shows its status instead.
    static func showsRequest(needsInvoiceRefresh: Bool, isReceiveUnavailable: Bool) -> Bool {
        !needsInvoiceRefresh && !isReceiveUnavailable
    }

    /// The request to advertise: only while the QR page is on screen, with nothing pushed or presented over it, and
    /// the app active.
    static func advertisedRequest(_ request: String?, isShown: Bool, isCovered: Bool, isActive: Bool) -> String? {
        isShown && !isCovered && isActive ? request : nil
    }

    /// Whether a pushed route (Edit), the passphrase prompt or the hardware pairing sheet covers the QR page. A
    /// presented sheet or a pop by swipe does not trigger `onAppear` or `onDisappear` when it changes.
    private var isQrCovered: Bool {
        !navigationPath.isEmpty || isPassphrasePromptCoveringPager || trezorManager.showPairingCode
            || HwQrSigner.shared.request != nil
    }

    private func updateNearbyAdvertising() {
        if let request = Self.advertisedRequest(
            nearbyRequest, isShown: isShown, isCovered: isQrCovered, isActive: scenePhase == .active
        ) {
            nearbyAdvertiser.start(request: request)
        } else {
            nearbyAdvertiser.stop()
        }
    }

    private func receiveUnavailable(for tab: ReceiveTab) -> Bool {
        if tab != .hardware, wallet.isReceiveAddressTypeRefreshPending {
            return true
        }
        guard tab == .unified || tab == .spending else { return false }
        return wallet.isReceiveInvoiceUpdating || wallet.receiveInvoiceError != nil ||
            (tab == .unified && !wallet.hasCoherentReceiveInvoice) ||
            // A cached invoice keeps Spending shown until the refresh, but with no way to receive it may have expired.
            (tab == .spending && !wallet.canCreateReceiveLightningInvoice)
    }

    private func receiveRefreshStatus(for tab: ReceiveTab) -> some View {
        VStack(spacing: 16) {
            if !wallet.isReceiveInvoiceUpdating, let error = wallet.receiveInvoiceError {
                BodyMText(error, textColor: .textSecondary)
                    .multilineTextAlignment(.center)
                CustomButton(title: t("common__try_again"), variant: .tertiary) {
                    refreshAttempt += 1
                }
                .accessibilityIdentifier("ReceiveRetry")
            }
            pendingQrArea(for: tab)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isOpeningRequest: Bool {
        needsInvoiceRefresh || hasUnpublishedDraftTags
    }

    /// Savings shows its saved address at once. The refresh that runs beside it replaces one that was used.
    private func pendingQrArea(for tab: ReceiveTab, uri: String? = nil) -> some View {
        let canEdit = !wallet.isReceiveAddressTypeRefreshPending &&
            (!isOpeningRequest || wallet.isOpeningReceiveReadyForEdit)
        return QrArea(
            uri: uri ?? "", imageAsset: uri == nil ? nil : "btc", accentColor: tab == .spending ? .purpleAccent : .brandAccent,
            onEdit: canEdit ? { openEditWhileLoading(for: tab) } : nil
        )
        .id(uri)
    }

    private func openEditWhileLoading(for tab: ReceiveTab) {
        guard navigationPath.isEmpty, !wallet.isReceiveAddressTypeRefreshPending,
              let route = editRoute(for: tab, keepsTagsInDraft: isOpeningRequest)
        else { return }
        if isOpeningRequest {
            guard wallet.cancelOpeningReceiveRefreshForEdit() else { return }
            hasUnpublishedDraftTags = true
        }
        navigationPath.append(route)
    }

    private func qrConfig(for tab: ReceiveTab) -> (uri: String, imageAsset: String, accentColor: Color) {
        switch tab {
        case .savings:
            return (
                uri: stripLightningFromBip21(wallet.bip21),
                imageAsset: "btc",
                accentColor: .brandAccent
            )
        case .unified:
            return (
                // Without an address a bitcoin link would name none, which not every wallet can read
                uri: !wallet.hasCoherentReceiveInvoice ? "" : wallet.isWaitingForReceiveAddress ? wallet.bolt11 : wallet.bip21,
                imageAsset: "btc-and-ln",
                accentColor: .brandAccent
            )
        case .spending:
            return (
                uri: wallet.bolt11,
                imageAsset: "ln",
                accentColor: .purpleAccent
            )
        case .usdt:
            return (uri: usdt.receiveUri, imageAsset: "tether-circle", accentColor: .usdtAccent)
        case .hardware:
            return (uri: "", imageAsset: "btc-circle-blue", accentColor: .blueAccent)
        }
    }

    func detailsContent(for tab: ReceiveTab) -> some View {
        VStack {
            let addressPairs: [CopyAddressPair] = {
                var pairs: [CopyAddressPair] = []

                switch tab {
                case .savings:
                    // Savings: only onchain address
                    if !wallet.onchainAddress.isEmpty {
                        pairs.append(
                            CopyAddressPair(
                                title: t("wallet__receive_bitcoin_invoice"),
                                address: wallet.onchainAddress,
                                type: .onchain
                            )
                        )
                    }
                case .spending:
                    // Spending: bolt11
                    if !wallet.bolt11.isEmpty {
                        pairs.append(
                            CopyAddressPair(
                                title: t("wallet__receive_lightning_invoice"),
                                address: wallet.bolt11,
                                type: .lightning
                            )
                        )
                    }
                case .unified:
                    // Unified: both onchain and lightning
                    if !wallet.onchainAddress.isEmpty {
                        pairs.append(
                            CopyAddressPair(
                                title: t("wallet__receive_bitcoin_invoice"),
                                address: wallet.onchainAddress,
                                type: .onchain
                            )
                        )
                    }

                    if !wallet.bolt11.isEmpty {
                        pairs.append(
                            CopyAddressPair(
                                title: t("wallet__receive_lightning_invoice"),
                                address: wallet.bolt11,
                                type: .lightning
                            )
                        )
                    }
                case .usdt:
                    pairs.append(CopyAddressPair(title: t("wallet__activity_address"), address: usdt.address, type: .onchain))
                case .hardware:
                    if let hardwareAddress = displayedHardwareAddress {
                        pairs.append(
                            CopyAddressPair(
                                title: t("wallet__receive_bitcoin_invoice"),
                                address: hardwareAddress.address,
                                type: .onchain
                            )
                        )
                    }
                }

                return pairs
            }()

            if !addressPairs.isEmpty {
                CopyAddressCard(
                    addresses: addressPairs,
                    navigationPath: $navigationPath,
                    editRoute: editRoute(for: tab),
                    accentColor: tab == .hardware ? .blueAccent : nil
                )
            }

            Spacer()
        }
    }

    private func editRoute(for tab: ReceiveTab, keepsTagsInDraft: Bool = false) -> ReceiveRoute? {
        .edit(tab: tab, onchainOnly: tab == .hardware, keepsTagsInDraft: keepsTagsInDraft)
    }

    private struct ImageConfig {
        let name: String
        let offset: (x: CGFloat, y: CGFloat)
    }

    enum RequestSource: Equatable {
        case node
        case spark
        /// The on-chain wallet is open and gives an address. It comes before a saved one, so that the address it gives
        /// does not ask for a second request.
        case savings
        case cachedBitcoin

        var hasLightning: Bool {
            self == .node || self == .spark
        }

        init?(isNodeRunning: Bool, canReceiveWithSpark: Bool, isSavingsOpen: Bool, hasCachedAddress: Bool) {
            if isNodeRunning {
                self = .node
            } else if canReceiveWithSpark {
                self = .spark
            } else if isSavingsOpen {
                self = .savings
            } else if hasCachedAddress {
                self = .cachedBitcoin
            } else {
                return nil
            }
        }
    }

    private struct RefreshTrigger: Equatable {
        let addressTypeChangeID: UUID
        let source: RequestSource
        let attempt: Int
    }

    private var requestSource: RequestSource? {
        RequestSource(
            isNodeRunning: wallet.nodeLifecycleState == .running,
            canReceiveWithSpark: wallet.canReceiveWithSpark,
            isSavingsOpen: onchain.current.isOpen,
            hasCachedAddress: !wallet.onchainAddress.isEmpty
        )
    }

    private var refreshTrigger: RefreshTrigger? {
        guard presentationIsReady, isShown, navigationPath.isEmpty, selectedTab != .usdt,
              let id = wallet.receiveAddressTypeRefreshID, let requestSource
        else { return nil }
        return RefreshTrigger(addressTypeChangeID: id, source: requestSource, attempt: refreshAttempt)
    }

    private func refreshBip21(for trigger: RefreshTrigger) async {
        func isCurrent() -> Bool {
            !Task.isCancelled && refreshTrigger == trigger && wallet.isReceiveWorkAvailable
        }

        guard isCurrent() else { return }
        invoiceRefreshFailed = false
        do {
            let startsNewRequest = isOpeningRequest
            repeat {
                let published = try await wallet.refreshReceiveRequest(
                    forceRefreshBolt11: startsNewRequest,
                    resetTags: startsNewRequest && !hasUnpublishedDraftTags,
                    allowsLightning: trigger.source.hasLightning,
                    allowsBitcoinFallback: true,
                    preparesOpeningRequestForEdit: startsNewRequest,
                    draftTags: hasUnpublishedDraftTags ? tagManager.selectedTagsArray : nil
                )
                guard isCurrent() else { return }
                if published {
                    needsInvoiceRefresh = false
                    hasUnpublishedDraftTags = false
                    return
                }
            } while startsNewRequest
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
            invoiceRefreshFailed = true
            app.toast(error)
        }
    }

    private var passphrasePromptBinding: Binding<Bool> {
        Binding(
            get: { passphraseRequest != nil },
            set: {
                if !$0, passphraseRequest != nil {
                    dismissPassphrase()
                }
            }
        )
    }

    @MainActor
    private func loadHardwareAddress() async {
        guard let walletId = selectedHardwareWalletId else {
            hardwareAddress = nil
            hardwareAddressLoadFailed = false
            return
        }
        isLoadingHardwareAddress = true
        hardwareAddressLoadFailed = false
        defer { isLoadingHardwareAddress = false }
        do {
            let address = try await hwWalletManager.getReceiveAddress(walletId: walletId)
            guard selectedHardwareWalletId == walletId else { return }
            hardwareAddress = address
        } catch is CancellationError {
            return
        } catch {
            hardwareAddress = nil
            hardwareAddressLoadFailed = true
            Logger.error(error, context: "ReceiveQr failed to load hardware address")
        }
    }

    @MainActor
    private func verifyHardwareAddress(_ request: HardwareVerificationRequest) async {
        guard !isVerifyingHardwareAddress, !Task.isCancelled, currentHardwareVerification == request else { return }

        isVerifyingHardwareAddress = true
        defer { isVerifyingHardwareAddress = false }
        do {
            try await engagedSession.perform(walletId: request.walletId) {
                try await hwWalletManager.verifyReceiveAddress(walletId: request.walletId, receiveAddress: request.address)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, currentHardwareVerification == request else { return }
            if case HwPassphraseError.required = error {
                passphraseRequest = request
            } else {
                showHardwareVerifyError(error)
            }
        }
    }

    private func startHardwareAddressVerification() {
        guard verifyTask == nil, let request = currentHardwareVerification else { return }
        verifyTask = Task { @MainActor in
            defer { verifyTask = nil }
            await verifyHardwareAddress(request)
        }
    }

    private func reconnectWithPassphrase(_ passphrase: String) {
        guard passphraseTask == nil, let request = passphraseRequest, currentHardwareVerification == request else { return }
        isVerifyingPassphrase = true
        passphraseTask = Task { @MainActor in
            defer {
                isVerifyingPassphrase = false
                passphraseTask = nil
            }
            await request.resumeAfterReconnect(
                using: engagedSession,
                context: { (prompt: passphraseRequest, visible: currentHardwareVerification) },
                reconnect: {
                    try await hwWalletManager.reconnectWithPassphrase(walletId: request.walletId, passphrase: passphrase)
                },
                retry: { request in
                    passphraseRequest = nil
                    await verifyHardwareAddress(request)
                },
                onFailure: { error in
                    if case HwPassphraseError.mismatch = error {
                        app.toast(HwTransferError.passphraseMismatch)
                    } else {
                        showHardwareVerifyError(error)
                    }
                }
            )
        }
    }

    private func dismissPassphrase() {
        passphraseTask?.cancel()
        passphraseRequest = nil
        isVerifyingPassphrase = false
        engagedSession.release(through: hwWalletManager)
    }

    /// The wallet or address on screen changed, so a verification still in progress is for one no
    /// longer shown.
    private func abandonHardwareVerification() {
        engagedSession.invalidate(through: hwWalletManager)
        verifyTask?.cancel()
        verifyTask = nil
        passphraseTask?.cancel()
        if passphraseRequest != nil {
            dismissPassphrase()
        }
    }

    private func showHardwareVerifyError(_ error: Error) {
        if error.isHwUserCancellation() {
            return
        }
        if error is HwWalletMismatchError {
            app.toast(HwTransferError.walletMismatch)
        } else if let vendor = error.hwBusyVendor {
            app.toast(HwTransferError.deviceBusy(vendor))
        } else {
            app.toast(error)
        }
    }

    /// Strips the lightning parameter from a BIP21 URI while keeping other parameters
    /// - Parameter bip21: The original BIP21 URI string
    /// - Returns: BIP21 URI with lightning parameter removed
    private func stripLightningFromBip21(_ bip21: String) -> String {
        guard let url = URL(string: bip21),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            return bip21
        }

        // Filter out lightning parameter but keep other parameters like amount
        let filteredQueryItems = components.queryItems?.filter { $0.name != "lightning" } ?? []

        var newComponents = components
        newComponents.queryItems = filteredQueryItems.isEmpty ? nil : filteredQueryItems

        return newComponents.url?.absoluteString ?? bip21
    }
}
