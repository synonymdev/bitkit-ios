import SwiftUI

enum SheetID: String, CaseIterable {
    case addTag
    case appUpdate
    case backup
    case boost
    case connectionClosed
    case forceTransfer
    case forgotPin
    case highBalance
    case lnurlAuth
    case lnurlWithdraw
    case pubkyAuthApproval
    case notifications
    case paymentRequest
    case contactPayment
    case quickpay
    case nfcIntro
    case usdtIntro
    case receive
    case receivedTx
    case btcpayConnection
    case scanner
    case security
    case send
    case tagFilter
    case transferUnavailable
    case dateRangeSelector
    case widgets
    case hardwareConnect
    case hardwarePairing
    case renameHardwareWallet
}

struct SheetConfiguration {
    let id: SheetID
    let data: Any?
    let presentationID = UUID()
    let sendState: SendPresentationState?

    init(id: SheetID, data: Any?) {
        self.id = id
        self.data = data
        if id == .send {
            let item = data as? SendSheetItem
            let route = (data as? SendConfig)?.initialRoute ?? item?.initialRoute ?? .options
            sendState = item?.state ?? SendPresentationState(initialRoute: route)
        } else {
            sendState = nil
        }
    }
}

class SheetViewModel: ObservableObject {
    /// How long a closing sheet animates out before the next sheet may be shown.
    static let replacementDelaySeconds: TimeInterval = 0.7

    @Published var activeSheetConfiguration: SheetConfiguration? = nil {
        didSet {
            if oldValue?.presentationID != activeSheetConfiguration?.presentationID {
                presentationVersion &+= 1
                let cleanup = oldValue?.sendState?.onDismiss
                oldValue?.sendState?.onDismiss = nil
                cleanup?()
                if oldValue != nil, activeSheetConfiguration == nil {
                    // The closed sheet animates out for the replacement delay before the next may be shown.
                    isClosingSheet = true
                    let closedVersion = presentationVersion
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.replacementDelaySeconds) { [weak self] in
                        guard let self, presentationVersion == closedVersion else { return }
                        isClosingSheet = false
                        runWhenSheetsClosed()
                    }
                }
            }
        }
    }

    /// What waits for the sheets to close: run once no sheet is open, none is being replaced, and the last one closed
    /// has finished animating out.
    private var afterSheetsClose: (() -> Void)?
    /// Set from a sheet closing until it has finished animating out, while no other sheet was shown since.
    @Published private(set) var isClosingSheet = false

    /// No sheet is open, being replaced or still animating out, so a new one can be shown now.
    var areSheetsClosed: Bool {
        activeSheetConfiguration == nil && !isReplacingSheet && !isClosingSheet && pendingReplacements.isEmpty
    }

    /// Runs `action` once no sheet is open and the last one has finished closing: at once when none is open or being
    /// replaced, else after the open one closes and the replacement delay passes. A later call replaces an earlier one.
    func performWhenSheetsClosed(_ action: @escaping () -> Void) {
        afterSheetsClose = action
        runWhenSheetsClosed()
    }

    private func runWhenSheetsClosed() {
        guard areSheetsClosed, let action = afterSheetsClose else { return }
        afterSheetsClose = nil
        action()
    }

    @Published var hardwareConnectHandlesPairing = false
    @Published private(set) var isReplacingSheet = false
    @Published private(set) var replacingSheetID: SheetID?
    /// Deferred replacements that have not run yet, by id. An owner can cancel its own with `cancelReplacement`.
    private var pendingReplacements: Set<Int> = []
    private var nextReplacementID = 0
    private var presentationVersion = 0
    /// The id of the most recent deferred replacement.
    private(set) var latestReplacementID: Int?

    var isPubkyAuthApprovalShownOrPending: Bool {
        activeSheetConfiguration?.id == .pubkyAuthApproval || replacingSheetID == .pubkyAuthApproval
    }

    /// Shows a sheet. When another sheet is open, it closes first and the new one opens after a delay; the new one opens
    /// only if `isCurrent` still holds then (e.g. the app has not locked since the route asked for it).
    func showSheet(_ id: SheetID, data: Any? = nil, isCurrent: @escaping () -> Bool = { true }) {
        if activeSheetConfiguration?.id == .send, id == .receivedTx {
            Logger.debug("Skipping received-transaction sheet while send is active", context: "SheetViewModel")
            return
        }
        if isAnySheetOpen {
            // If any other sheet is open, close it and delay before showing the new sheet
            // to prevent the new sheet from closing immediately (bug)
            isReplacingSheet = true
            replacingSheetID = id
            hideSheet()
            let replacement = beginReplacement()

            DispatchQueue.main.asyncAfter(deadline: .now() + Self.replacementDelaySeconds) { [weak self] in
                guard let self else { return }
                isReplacingSheet = false
                if replacingSheetID == id {
                    replacingSheetID = nil
                }
                guard pendingReplacements.remove(replacement) != nil else { return }
                guard isCurrent() else {
                    Logger.debug("Dropped sheet \(id.rawValue): its route is no longer current", context: "SheetViewModel")
                    runWhenSheetsClosed()
                    return
                }
                Logger.debug("Showing sheet \(id.rawValue) after delay", context: "SheetViewModel")
                activeSheetConfiguration = SheetConfiguration(id: id, data: data)
                playHaptics(for: id)

                // Notify timed sheet manager
                Task { @MainActor in
                    TimedSheetManager.shared.onSheetShown()
                }
            }
        } else {
            isReplacingSheet = false
            // If no sheet is open, show the new sheet immediately
            Logger.debug("Showing sheet \(id.rawValue)", context: "SheetViewModel")
            activeSheetConfiguration = SheetConfiguration(id: id, data: data)
            playHaptics(for: id)

            // Notify timed sheet manager
            Task { @MainActor in
                TimedSheetManager.shared.onSheetShown()
            }
        }
    }

    func hideSheet(reason: String? = nil, file: String = #file, function: String = #function, line: Int = #line) {
        if let config = activeSheetConfiguration {
            if !isReplacingSheet {
                (config.data as? SendConfig)?.onDismiss?()
            }
            let fallback = "\(URL(fileURLWithPath: file).lastPathComponent):\(line) \(function)"
            let reasonText = " reason: \(reason ?? fallback)"
            Logger.debug("Hiding sheet \(config.id.rawValue)\(reasonText)", context: "SheetViewModel")
        } else {
            let fallback = "\(URL(fileURLWithPath: file).lastPathComponent):\(line) \(function)"
            let reasonText = " reason: \(reason ?? fallback)"
            Logger.debug("hideSheet called with no active sheet\(reasonText)", context: "SheetViewModel")
        }
        activeSheetConfiguration = nil

        // Notify timed sheet manager
        Task { @MainActor in
            TimedSheetManager.shared.onSheetDismissed()
        }
    }

    func hideSheetBeforePerforming(reason: String, onDiscard: @escaping () -> Void = {}, action: @escaping () -> Void) {
        guard isAnySheetOpen else {
            action()
            return
        }

        isReplacingSheet = true
        hideSheet(reason: reason)
        let replacement = beginReplacement()
        let expectedPresentationVersion = presentationVersion
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.replacementDelaySeconds) { [weak self] in
            guard let self else { return }
            let isLatestReplacement = latestReplacementID == replacement
            if isLatestReplacement {
                isReplacingSheet = false
            }
            // What waits for the sheets runs once this replacement has done its part, unless that opened a sheet.
            defer { runWhenSheetsClosed() }
            guard pendingReplacements.remove(replacement) != nil, isLatestReplacement,
                  presentationVersion == expectedPresentationVersion, activeSheetConfiguration == nil
            else {
                onDiscard()
                return
            }
            action()
        }
    }

    private func beginReplacement() -> Int {
        nextReplacementID += 1
        pendingReplacements.insert(nextReplacementID)
        latestReplacementID = nextReplacementID
        return nextReplacementID
    }

    /// Stops a deferred replacement that has not run yet: its sheet is not shown and its action does not run.
    func cancelReplacement(_ id: Int) {
        pendingReplacements.remove(id)
        runWhenSheetsClosed()
    }

    func hideSheetIfActive(_ id: SheetID, reason: String? = nil, file: String = #file, function: String = #function, line: Int = #line) {
        guard activeSheetConfiguration?.id == id else {
            let fallback = "\(URL(fileURLWithPath: file).lastPathComponent):\(line) \(function)"
            let reasonText = " reason: \(reason ?? fallback)"
            let activeId = activeSheetConfiguration?.id.rawValue ?? "none"
            Logger.debug("hideSheetIfActive skipped for \(id.rawValue) (active: \(activeId))\(reasonText)", context: "SheetViewModel")
            return
        }
        hideSheet(reason: reason, file: file, function: function, line: line)
    }

    /// Hides the sheet only while this presentation is still the active one, so a replaced sheet's dismiss
    /// cannot hide the newer sheet that took its place, even when both share a sheet ID.
    func hideSheetIfActive(presentationID: UUID, reason: String? = nil, file: String = #file, function: String = #function, line: Int = #line) {
        guard activeSheetConfiguration?.presentationID == presentationID else {
            let fallback = "\(URL(fileURLWithPath: file).lastPathComponent):\(line) \(function)"
            let reasonText = " reason: \(reason ?? fallback)"
            let activeId = activeSheetConfiguration?.id.rawValue ?? "none"
            Logger.debug("hideSheetIfActive skipped for a replaced presentation (active: \(activeId))\(reasonText)", context: "SheetViewModel")
            return
        }
        hideSheet(reason: reason, file: file, function: function, line: line)
    }

    /// Presentations that appeared and are not dismissed yet, oldest first. SwiftUI dismisses them in the order
    /// they appeared, but a replacement can appear before the replaced sheet's dismiss callback runs.
    private var shownPresentationIDs: [UUID] = []

    func markSheetShown(presentationID: UUID) {
        guard !shownPresentationIDs.contains(presentationID) else { return }
        shownPresentationIDs.append(presentationID)
    }

    /// Call from a sheet's onDismiss: hides the sheet only when the dismissed presentation is still the active one.
    func hideDismissedSheet(reason: String? = nil, file: String = #file, function: String = #function, line: Int = #line) {
        guard !shownPresentationIDs.isEmpty else { return }
        let presentationID = shownPresentationIDs.removeFirst()
        hideSheetIfActive(presentationID: presentationID, reason: reason, file: file, function: function, line: line)
    }

    var isAnySheetOpen: Bool {
        return activeSheetConfiguration != nil
    }

    var canPresentReceivedTx: Bool {
        !isReplacingSheet && (activeSheetConfiguration == nil || activeSheetConfiguration?.id == .receive)
    }

    private func playHaptics(for sheetId: SheetID) {
        sheetId == .receivedTx ? Haptics.notify(.success) : Haptics.play(.openSheet)
    }

    // MARK: - Adapter Properties for SwiftUI Sheet Presentation

    var addTagSheetItem: AddTagSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .addTag, let addTagConfig = config.data as? AddTagConfig else { return nil }
            return AddTagSheetItem(activityId: addTagConfig.activityId, walletId: addTagConfig.walletId)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var appUpdateSheetItem: AppUpdateSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .appUpdate else { return nil }
            return AppUpdateSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var backupSheetItem: BackupSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .backup else { return nil }
            let backupConfig = config.data as? BackupConfig
            let initialRoute = backupConfig?.initialRoute ?? .intro
            return BackupSheetItem(initialRoute: initialRoute)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var boostSheetItem: BoostSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .boost else { return nil }
            let boostConfig = config.data as? BoostConfig
            guard let onchainActivity = boostConfig?.onchainActivity else { return nil }
            return BoostSheetItem(onchainActivity: onchainActivity)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var transferUnavailableSheetItem: TransferUnavailableSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .transferUnavailable else { return nil }
            return TransferUnavailableSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var connectionClosedSheetItem: ConnectionClosedSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .connectionClosed else { return nil }
            return ConnectionClosedSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var forgotPinSheetItem: ForgotPinSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .forgotPin else { return nil }
            return ForgotPinSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var highBalanceSheetItem: HighBalanceSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .highBalance else { return nil }
            return HighBalanceSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var lnurlAuthSheetItem: LnurlAuthSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .lnurlAuth else { return nil }
            let lnurlAuthConfig = config.data as? LnurlAuthConfig
            guard let lnurl = lnurlAuthConfig?.lnurl, let authData = lnurlAuthConfig?.authData else { return nil }
            return LnurlAuthSheetItem(lnurl: lnurl, authData: authData)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var lnurlWithdrawSheetItem: LnurlWithdrawSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .lnurlWithdraw else { return nil }
            let lnurlWithdrawConfig = config.data as? LnurlWithdrawConfig
            let initialRoute = lnurlWithdrawConfig?.initialRoute ?? .amount
            return LnurlWithdrawSheetItem(initialRoute: initialRoute)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var pubkyAuthApprovalSheetItem: PubkyAuthApprovalSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .pubkyAuthApproval else { return nil }
            let pubkyConfig = config.data as? PubkyAuthApprovalConfig
            guard let request = pubkyConfig?.request else { return nil }
            return PubkyAuthApprovalSheetItem(request: request, presentationID: config.presentationID)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var notificationsSheetItem: NotificationsSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .notifications else { return nil }
            return NotificationsSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var paymentRequestSheetItem: PaymentRequestSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .paymentRequest,
                  let request = config.data as? PaykitIncomingRequest
            else { return nil }
            return PaymentRequestSheetItem(request: request, presentationID: config.presentationID)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var contactPaymentSheetItem: ContactPaymentSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .contactPayment else { return nil }
            return config.data as? ContactPaymentSheetItem
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var usdtIntroSheetItem: UsdtIntroSheetItem? {
        get {
            guard activeSheetConfiguration?.id == .usdtIntro else { return nil }
            return UsdtIntroSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var quickpaySheetItem: QuickpaySheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .quickpay else { return nil }
            return QuickpaySheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var nfcIntroSheetItem: NfcIntroSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .nfcIntro else { return nil }
            return NfcIntroSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var receiveSheetItem: ReceiveSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .receive else { return nil }
            let receiveConfig = config.data as? ReceiveConfig
            let initialRoute = receiveConfig?.initialRoute ?? .qr(tab: nil)
            return ReceiveSheetItem(id: config.presentationID, initialRoute: initialRoute, hardwareWalletId: receiveConfig?.hardwareWalletId)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var receivedTxSheetItem: ReceivedTxSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .receivedTx else { return nil }
            let receivedTxConfig = config.data as? ReceivedTxSheetDetails
            guard let details = receivedTxConfig else { return nil }
            return ReceivedTxSheetItem(details: details)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var hardwareConnectSheetItem: HardwareConnectSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .hardwareConnect else { return nil }
            return HardwareConnectSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var hardwarePairingSheetItem: HardwarePairingSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .hardwarePairing else { return nil }
            return HardwarePairingSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var renameHardwareWalletSheetItem: RenameHardwareWalletSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .renameHardwareWallet,
                  let data = config.data as? RenameHardwareWalletConfig else { return nil }
            return RenameHardwareWalletSheetItem(walletId: data.walletId, currentName: data.currentName)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var scannerSheetItem: ScannerSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .scanner else { return nil }
            return ScannerSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var btcpayConnectionSheetItem: BTCPayConnectionSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .btcpayConnection else { return nil }
            let btcpayConfig = config.data as? BTCPayConnectionConfig
            guard let setup = btcpayConfig?.setup else { return nil }
            return BTCPayConnectionSheetItem(setup: setup)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var securitySheetItem: SecuritySheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .security else { return nil }
            let securityConfig = config.data as? SecurityConfig
            let initialRoute = securityConfig?.initialRoute ?? .intro
            return SecuritySheetItem(initialRoute: initialRoute)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var sendSheetItem: SendSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .send else { return nil }
            let sendConfig = config.data as? SendConfig
            let initialRoute = sendConfig?.initialRoute ?? .options
            return SendSheetItem(
                presentationID: config.presentationID,
                state: config.sendState,
                initialRoute: initialRoute,
                hardwareWalletId: sendConfig?.hardwareWalletId
            )
        }
        set {
            if newValue == nil {
                hideSheet(reason: "Send sheet dismissed")
            }
        }
    }

    var forceTransferSheetItem: ForceTransferSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .forceTransfer else { return nil }
            return ForceTransferSheetItem()
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }

    var widgetsSheetItem: WidgetsSheetItem? {
        get {
            guard let config = activeSheetConfiguration, config.id == .widgets else { return nil }
            let widgetsConfig = config.data as? WidgetsConfig
            let initialRoute = widgetsConfig?.initialRoute ?? .list
            return WidgetsSheetItem(initialRoute: initialRoute)
        }
        set {
            if newValue == nil {
                activeSheetConfiguration = nil
            }
        }
    }
}
