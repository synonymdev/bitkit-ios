import enum BitkitCore.OnchainWalletError
import Combine
import Foundation
import LDKNode
import SwiftUI
import UserNotifications

/// Avoids conflict with AddressViewer.AddressType
typealias AddressScriptType = AddressType

enum CoinSelectionMethod: String, CaseIterable {
    case manual
    case autopilot
}

enum QuickpaySettingChange: Equatable {
    case enabled(Bool)
    case amount(Double)
    case dailyLimitMultiplier(Double)
}

extension OnchainCoinSelection {
    var stringValue: String {
        switch self {
        case .branchAndBound:
            return "branchAndBound"
        case .largestFirst:
            return "largestFirst"
        case .oldestFirst:
            return "oldestFirst"
        case .singleRandomDraw:
            return "singleRandomDraw"
        }
    }

    static func from(stringValue: String) -> OnchainCoinSelection {
        switch stringValue {
        case "branchAndBound":
            return .branchAndBound
        case "largestFirst":
            return .largestFirst
        case "oldestFirst":
            return .oldestFirst
        case "singleRandomDraw":
            return .singleRandomDraw
        default:
            return .largestFirst // Default fallback
        }
    }
}

@MainActor
class SettingsViewModel: NSObject, ObservableObject {
    static let shared = SettingsViewModel()

    private let defaults = UserDefaults.standard

    /// Set from outside by tests only.
    @Published var isChangingAddressType = false
    /// The running change is one of the selected type.
    private var isSelectingAddressType = false
    /// `monitorReturnedTypes` runs.
    private var isReturningAddressTypes = false
    /// `lookAtOffTypes` runs.
    private var isLookingAtOffTypes = false
    /// The types that are on again while nobody was told.
    private var untoldAddressTypes: [AddressScriptType] = []
    /// The selected type changed, and the receive address is not one of it yet.
    private var owesAddressOfSelectedType = false
    /// The address type calls collapse failures into `false`; this keeps the cause available for diagnostics.
    private(set) var lastAddressTypeError: Error?
    /// Set during restore when backup contained explicit monitored address types.
    private(set) var restoredMonitoredTypesFromBackup = false
    private var observedKeys: Set<String> = []

    // Reactive publishers for settings changes (used by BackupService)
    private let settingsSubject = PassthroughSubject<[String: Any], Never>()
    private let widgetsSubject = PassthroughSubject<Data?, Never>()
    private let appStateSubject = PassthroughSubject<Void, Never>()

    var settingsPublisher: AnyPublisher<[String: Any], Never> {
        settingsSubject
            .removeDuplicates { old, new in
                NSDictionary(dictionary: old).isEqual(to: new)
            }
            .eraseToAnyPublisher()
    }

    var widgetsPublisher: AnyPublisher<Data?, Never> {
        widgetsSubject
            .removeDuplicates { old, new in
                if let old, let new {
                    return old.elementsEqual(new)
                }
                return old == nil && new == nil
            }
            .eraseToAnyPublisher()
    }

    var appStatePublisher: AnyPublisher<Void, Never> {
        appStateSubject.eraseToAnyPublisher()
    }

    /// Security & Privacy Settings
    @AppStorage("swipeBalanceToHide") private var _swipeBalanceToHide: Bool = true

    var swipeBalanceToHide: Bool {
        get { _swipeBalanceToHide }
        set {
            _swipeBalanceToHide = newValue
            if !newValue {
                // If they disable the swipe to hide, we should keep the balance visible else they'll never see it
                hideBalance = false
            }
        }
    }

    @AppStorage("defaultTransactionSpeed") var defaultTransactionSpeed: TransactionSpeed = .normal
    @AppStorage("hideBalance") var hideBalance: Bool = false
    @AppStorage(UsdtPreference.key) var usdtPreference: UsdtPreference = .undecided

    @AppStorage("hideBalanceOnOpen") var hideBalanceOnOpen: Bool = false
    @AppStorage("readClipboard") var readClipboard: Bool = false
    @AppStorage("warnWhenSendingOver100") var warnWhenSendingOver100: Bool = false
    // QuickPay: change only through `changeQuickpaySetting`, which asks for the payment PIN before QuickPay may spend more.
    @AppStorage("enableQuickpay") private(set) var enableQuickpay: Bool = false
    @AppStorage("enableNearbyPayments") var enableNearbyPayments: Bool = true
    @AppStorage("quickpayAmount") private(set) var quickpayAmount: Double = 5
    @AppStorage("quickpayDailyLimitMultiplier") private(set) var quickpayDailyLimitMultiplier: Double = 5
    private var pendingQuickpayChangeID: UUID?
    @AppStorage("enableNotifications") var enableNotifications: Bool = false
    @AppStorage("ignoresSwitchUnitToast") var ignoresSwitchUnitToast: Bool = false
    @AppStorage("ignoresHideBalanceToast") var ignoresHideBalanceToast: Bool = false

    // PIN Management
    @Published var pinEnabled: Bool = false
    @AppStorage("requirePinForPayments") var requirePinForPayments: Bool = false
    @AppStorage("useBiometrics") var useBiometrics: Bool = false

    var requiresPaymentAuthorization: Bool {
        requirePinForPayments && pinEnabled
    }

    // Electrum Server Settings
    @Published var electrumHost: String = ""
    @Published var electrumPort: String = ""
    @Published var electrumSelectedProtocol: ElectrumProtocol = .tcp
    @Published var electrumCurrentServer: ElectrumServer
    @Published var electrumIsConnected: Bool = false
    @Published var electrumIsLoading: Bool = false

    private(set) var serverConnectionGeneration = UUID()
    private var serverConnectionTasks: [UUID: Task<Void, Never>] = [:]
    private var isWipingServerSettings = false

    // Services
    let lightningService: LightningService
    var addressTypeWork = OnchainAddressTypeWork()
    private var onchainBackend: any OnchainBackend {
        addressTypeWork.wallet()
    }

    let electrumConfigService: ElectrumConfigService
    let rgsConfigService: RgsConfigService

    // MARK: - Settings Keys Configuration (for backup/restore)

    // Uses SettingsBackupConfig for configuration data (non-actor type)

    // MARK: - Initialization

    override private init() {
        lightningService = .shared
        electrumConfigService = ElectrumConfigService()
        rgsConfigService = RgsConfigService()
        electrumCurrentServer = electrumConfigService.getCurrentServer()

        super.init()

        // Initialize publishers with current state
        settingsSubject.send(getSettingsDictionary())
        widgetsSubject.send(defaults.data(forKey: "savedWidgets"))

        // Set up KVO observation
        for key in SettingsBackupConfig.settingsKeys {
            defaults.addObserver(self, forKeyPath: key, options: [.new], context: nil)
            observedKeys.insert(key)
        }
        defaults.addObserver(self, forKeyPath: "savedWidgets", options: [.new], context: nil)
        observedKeys.insert("savedWidgets")

        for key in SettingsBackupConfig.appStateKeys {
            defaults.addObserver(self, forKeyPath: key, options: [.new], context: nil)
            observedKeys.insert(key)
        }

        if hideBalanceOnOpen {
            hideBalance = true
        }

        updatePinEnabledState()
    }

    deinit {
        for key in observedKeys {
            defaults.removeObserver(self, forKeyPath: key)
        }
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        Task { @MainActor in
            if SettingsBackupConfig.settingsKeys.contains(keyPath ?? "") {
                settingsSubject.send(getSettingsDictionary())
            } else if keyPath == "savedWidgets" {
                widgetsSubject.send(defaults.data(forKey: "savedWidgets"))
            } else if SettingsBackupConfig.appStateKeys.contains(keyPath ?? "") {
                appStateSubject.send()
            }
        }
    }

    nonisolated func notifyAppStateChanged() {
        Task { @MainActor in
            appStateSubject.send()
        }
    }

    /// Call after removePersistentDomain; singleton retains stale @AppStorage values.
    func resetToDefaults() {
        invalidateServerConnections()
        _swipeBalanceToHide = true
        defaultTransactionSpeed = .normal
        hideBalance = false
        usdtPreference = .undecided
        hideBalanceOnOpen = false
        readClipboard = false
        warnWhenSendingOver100 = false
        enableQuickpay = false
        enableNearbyPayments = true
        quickpayAmount = 5
        quickpayDailyLimitMultiplier = 5
        enableNotifications = false
        UserDefaults.standard.set(PaykitFeatureFlags.uiEnabledByDefault, forKey: PaykitFeatureFlags.uiEnabledKey)
        UserDefaults.standard.set(false, forKey: PrivatePaykitService.publishingEnabledKey)
        UserDefaults.standard.set(false, forKey: PublicPaykitService.publishingEnabledKey)
        UserDefaults.standard.set(false, forKey: PublicPaykitService.cleanupPendingKey)
        UserDefaults.standard.set(false, forKey: ContactPaymentsService.confirmedPreferenceKey)
        UserDefaults.standard.set(true, forKey: PublicPaykitService.lightningPaymentOptionEnabledKey)
        UserDefaults.standard.set(true, forKey: PublicPaykitService.onchainPaymentOptionEnabledKey)
        ignoresSwitchUnitToast = false
        ignoresHideBalanceToast = false
        requirePinForPayments = false
        useBiometrics = false
        showWidgets = true
        _coinSelectionMethod = CoinSelectionMethod.autopilot.rawValue
        _coinSelectionAlgorithm = OnchainCoinSelection.branchAndBound.stringValue
        _selectedAddressType = "nativeSegwit"
        _addressTypesToMonitor = "nativeSegwit"
        pinEnabled = false
        isChangingAddressType = false
        isSelectingAddressType = false
        untoldAddressTypes = []
        typesFoundToTell = []
        owesAddressOfSelectedType = false
        lastAddressTypeError = nil
        restoredMonitoredTypesFromBackup = false

        loadElectrumSettings()
        electrumIsConnected = false
        electrumIsLoading = false
    }

    // MARK: - QuickPay

    /// Saves a QuickPay change. While payments require a PIN, turning QuickPay on or raising a limit saves only once
    /// `authorize` approves; any other change saves at once and drops a change still waiting for approval.
    /// Only one change waits at a time: further raises are ignored until it is approved or rejected.
    /// - Returns: The approval task of a change that now waits, or nil when nothing waits.
    @discardableResult
    func changeQuickpaySetting(
        _ change: QuickpaySettingChange,
        authorize: @escaping @MainActor () async -> Bool
    ) -> Task<Void, Never>? {
        guard !isStoredQuickpaySetting(change) else { return nil }
        guard requiresPaymentAuthorization, raisesQuickpaySpending(change) else {
            pendingQuickpayChangeID = nil
            applyQuickpayChange(change)
            return nil
        }
        guard pendingQuickpayChangeID == nil else { return nil }

        let changeID = UUID()
        pendingQuickpayChangeID = changeID
        return Task {
            let isApproved = await authorize()
            guard pendingQuickpayChangeID == changeID else { return }
            pendingQuickpayChangeID = nil
            if isApproved {
                applyQuickpayChange(change)
            }
        }
    }

    private func isStoredQuickpaySetting(_ change: QuickpaySettingChange) -> Bool {
        switch change {
        case let .enabled(isEnabled): isEnabled == enableQuickpay
        case let .amount(amount): amount == quickpayAmount
        case let .dailyLimitMultiplier(multiplier): multiplier == quickpayDailyLimitMultiplier
        }
    }

    private func raisesQuickpaySpending(_ change: QuickpaySettingChange) -> Bool {
        switch change {
        case let .enabled(isEnabled):
            isEnabled && !enableQuickpay
        case let .amount(amount):
            amount > quickpayAmount
        case let .dailyLimitMultiplier(multiplier):
            // Spending uses the sanitized multiplier, so an unsupported stored value counts as the default.
            QuickPayLimits.sanitizedMultiplier(multiplier) > QuickPayLimits.sanitizedMultiplier(quickpayDailyLimitMultiplier)
        }
    }

    /// Re-reads the QuickPay settings after their UserDefaults keys were written directly, as a restore does.
    func reloadQuickpaySettingsFromDefaults() {
        enableQuickpay = defaults.bool(forKey: "enableQuickpay")
        quickpayAmount = defaults.double(forKey: "quickpayAmount")
        quickpayDailyLimitMultiplier = QuickPayLimits.sanitizedMultiplier(defaults.double(forKey: "quickpayDailyLimitMultiplier"))
    }

    private func applyQuickpayChange(_ change: QuickpaySettingChange) {
        switch change {
        case let .enabled(isEnabled): enableQuickpay = isEnabled
        case let .amount(amount): quickpayAmount = amount
        case let .dailyLimitMultiplier(multiplier): quickpayDailyLimitMultiplier = multiplier
        }
    }

    func isCurrentServerConnection(_ generation: UUID) -> Bool {
        generation == serverConnectionGeneration && !isWipingServerSettings && !Task.isCancelled
    }

    /// Invalidated attempts return nil so callers suppress stale toasts and navigation.
    func withServerConnection<Result>(_ operation: @escaping @MainActor (UUID) async -> Result?) async -> Result? {
        guard !isWipingServerSettings, !Task.isCancelled else { return nil }
        let generation = serverConnectionGeneration
        let id = UUID()
        var result: Result?
        let task = Task { result = await operation(generation) }
        serverConnectionTasks[id] = task
        defer { serverConnectionTasks.removeValue(forKey: id) }

        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard isCurrentServerConnection(generation) else { return nil }
        return result
    }

    func beginServerSettingsWipe() async {
        isWipingServerSettings = true
        invalidateServerConnections()
        // Rust restarts are not cooperatively cancellable; drain them before wiping node storage.
        let tasks = Array(serverConnectionTasks.values)
        for task in tasks {
            await task.value
        }
    }

    func endServerSettingsWipe() {
        isWipingServerSettings = false
    }

    private func invalidateServerConnections() {
        serverConnectionGeneration = UUID()
        electrumIsLoading = false
        for task in serverConnectionTasks.values {
            task.cancel()
        }
    }

    // MARK: - Computed Properties

    var isUsdtEnabled: Bool {
        Env.isUsdtEnabled && usdtPreference == .enabled
    }

    func protectUsdtFunds(_ hasProtectedFunds: Bool) {
        if hasProtectedFunds {
            usdtPreference = .enabled
        }
    }

    var electrumHasEdited: Bool {
        let formHost = electrumHost.trimmingCharacters(in: .whitespaces)
        let formPort = electrumPort.trimmingCharacters(in: .whitespaces)
        let formProtocol = electrumSelectedProtocol

        let hostChanged = formHost != electrumCurrentServer.host
        let portChanged = formPort != electrumCurrentServer.portString
        let protocolChanged = formProtocol != electrumCurrentServer.protocolType

        return hostChanged || portChanged || protocolChanged
    }

    var electrumCanConnect: Bool {
        return electrumHasEdited || !electrumIsConnected
    }

    /// Widget Settings
    @AppStorage("showWidgets") var showWidgets: Bool = true

    // Coin Selection Settings
    @AppStorage("coinSelectionMethod") private var _coinSelectionMethod: String = CoinSelectionMethod.autopilot.rawValue
    @AppStorage("coinSelectionAlgorithm") private var _coinSelectionAlgorithm: String = OnchainCoinSelection.branchAndBound.stringValue

    var coinSelectionMethod: CoinSelectionMethod {
        get {
            CoinSelectionMethod(rawValue: _coinSelectionMethod) ?? .autopilot
        }
        set {
            _coinSelectionMethod = newValue.rawValue
        }
    }

    var coinSelectionAlgorithm: OnchainCoinSelection {
        get {
            OnchainCoinSelection.from(stringValue: _coinSelectionAlgorithm)
        }
        set {
            _coinSelectionAlgorithm = newValue.stringValue
        }
    }

    /// Address Type Settings
    @AppStorage("selectedAddressType") private var _selectedAddressType: String = "nativeSegwit"

    @AppStorage("addressTypesToMonitor") private var _addressTypesToMonitor: String = "nativeSegwit"

    /// Parses a comma-separated string of address types, filtering invalid values.
    static func parseAddressTypesString(_ string: String) -> [AddressScriptType] {
        AddressType.parseCommaSeparated(string)
    }

    var addressTypesToMonitor: [AddressScriptType] {
        get {
            Self.parseAddressTypesString(_addressTypesToMonitor)
        }
        set {
            _addressTypesToMonitor = newValue.map(\.stringValue).joined(separator: ",")
        }
    }

    /// Check if an address type is being monitored
    func isMonitoring(_ addressType: AddressScriptType) -> Bool {
        addressTypesToMonitor.contains(addressType)
    }

    func getBalanceForAddressType(_ addressType: AddressScriptType) async throws -> UInt64 {
        let balance = try await onchainBackend.balance(account: OnchainAccount(addressType: addressType))
        return balance.totalSats
    }

    /// The wallet or the node already is as asked, which is no failure: treating it as one would leave the setting out of
    /// step with them for good.
    static func isAlreadyInDesiredState(_ error: Error, enabled: Bool) -> Bool {
        switch error as? OnchainWalletError ?? (error as? AppError)?.underlyingError as? OnchainWalletError {
        case .AddressTypeAlreadyMonitored: return enabled
        case .AddressTypeNotMonitored: return !enabled
        default: break
        }
        guard let nodeError = error as? NodeError ?? (error as? AppError)?.underlyingError as? NodeError else {
            return false
        }

        switch nodeError {
        case .AddressTypeAlreadyMonitored: return enabled
        case .AddressTypeNotMonitored: return !enabled
        default: return false
        }
    }

    /// Address types change in this order: the on-chain wallet adds or sets, the setting is saved, the running node
    /// follows, the on-chain wallet removes. So it always has every type the node has, which pays closed channels to its own
    /// addresses. An added type stays when the node refuses it: the node reads the setting at its next start.
    ///
    /// A wipe does not wait for this. Once one began nothing is stored and no wallet or node is changed any more: with one
    /// type too few the next wallet would leave out the coins of that type.
    func setMonitoring(_ addressType: AddressScriptType, enabled: Bool, wallet: WalletViewModel? = nil) async -> AddressTypeChange {
        // Two types can be tapped before the first change begins and the screen is disabled
        guard !isChangingAddressType else {
            lastAddressTypeError = AddressTypeChangeRunning()
            return .failed
        }
        guard enabled || addressType != .nativeSegwit else { return .failed }
        let isSameWallet = addressTypeWork.sameWallet()
        guard isSameWallet() else { return .stopped }

        do {
            // No other change begins until this one is made. The sync after it has no time limit
            isChangingAddressType = true
            lastAddressTypeError = nil
            defer { endAddressTypeChange(isSameWallet) }
            guard !refusesAddressTypeChange() else { return .failed }

            if enabled {
                guard !addressTypesToMonitor.contains(addressType) else { return .done }
                do {
                    try await startMonitoring(addressType, isSameWallet)
                } catch {
                    Logger.error("Failed to add address type to monitor: \(error)")
                    guard isSameWallet() else { return .stopped }
                    lastAddressTypeError = error
                    return .failed
                }
            } else {
                guard addressType != selectedAddressType else { return .failed }
                do {
                    // Money may still be found at any type until then
                    guard try await addressTypeWork.isHistoryComplete() else { throw OnchainWalletScanOwed(refusesSends: false) }
                    let balance = try await getBalanceForAddressType(addressType)
                    guard isSameWallet() else { return .stopped }
                    guard balance == 0 else {
                        // A second tap that was refused meanwhile left its own
                        lastAddressTypeError = nil
                        return .failed
                    }
                    try await refuseTypeInUse(addressType)
                    guard isSameWallet() else { return .stopped }
                    guard try await stopMonitoring(addressType, isSameWallet) else {
                        lastAddressTypeError = nil
                        return .failed
                    }
                } catch {
                    Logger.error("Failed to stop monitoring \(addressType): \(OnchainWalletService.redacted(error))")
                    Logger.debug("Failed to stop monitoring \(addressType): \(error)")
                    guard isSameWallet() else { return .stopped }
                    lastAddressTypeError = error
                    return .failed
                }
            }
        }

        // The change is made, so a failed sync only delays balances.
        do {
            try await onchainBackend.sync()
        } catch {
            Logger.warn("Changed monitoring of \(addressType) but sync failed: \(error)")
        }

        guard isSameWallet() else { return .stopped }
        wallet?.syncState()
        if !enabled, let wallet {
            await addressTypeWork.refreshContacts(wallet)
            guard isSameWallet() else { return .stopped }
            await addressTypeWork.refreshPublicAddress(wallet)
        }
        return isSameWallet() ? .done : .stopped
    }

    /// What the settings screen tells when `setMonitoring` failed.
    func monitoringFailure(_ addressType: AddressScriptType, enabled: Bool) -> (title: String, description: String) {
        let refusal = lastAddressTypeError.flatMap(OnchainReadiness.refusalText)
        let general = (t("settings__adv__addr_type_failed_title"), refusal ?? t("settings__adv__addr_type_monitored_failed_desc"))
        guard !enabled else { return general }

        let title = t("settings__adv__addr_type_cannot_disable_title")
        if let refusal {
            return (title, refusal)
        }
        if isRequiredRefundAddressType(addressType) {
            return (title, t("settings__adv__addr_type_cannot_disable_native_desc"))
        }
        // Only a type with a balance is refused without an error
        guard lastAddressTypeError == nil else { return general }
        return (title, t("settings__adv__addr_type_cannot_disable_balance_desc", variables: ["type": addressType.localizedTitle]))
    }

    /// After a wipe the next wallet may be at a change of its own. `resetToDefaults`, a step of the wipe, ends the old one.
    private func endAddressTypeChange(_ isSameWallet: @Sendable () -> Bool) {
        guard isSameWallet() else { return }
        isChangingAddressType = false
        isSelectingAddressType = false
    }

    /// A node that starts may have read the old types. It would keep one the on-chain wallet no longer has.
    private func refusesAddressTypeChange() -> Bool {
        guard addressTypeWork.isNodeStarting() else { return false }
        Logger.info("Address types stay as they are while the node starts")
        lastAddressTypeError = AddressTypeNodeStarting()
        return true
    }

    private func startMonitoring(_ addressType: AddressScriptType, _ isSameWallet: @Sendable () -> Bool) async throws {
        try await refuseClosedWallet()
        guard isSameWallet() else { throw CancellationError() }
        do {
            try await onchainBackend.addMonitoredAddressType(addressType)
        } catch where Self.isAlreadyInDesiredState(error, enabled: true) {
            Logger.info("The wallet already monitors \(addressType)")
        } catch {
            // It can have loaded the type before it failed
            guard isSameWallet() else { throw error }
            if await mayBeInWallet(addressType), isSameWallet() {
                ensureMonitoring(addressType)
                addressTypeWork.accountAdded()
            }
            throw error
        }
        guard isSameWallet() else { throw CancellationError() }
        ensureMonitoring(addressType)
        do {
            try await nodeFollows(enabled: true, isSameWallet) { try await $0.addMonitoredAddressType(addressType) }
        } catch {
            Logger.warn("The node takes \(addressType) at its next start: \(error)")
        }
        guard isSameWallet() else { throw CancellationError() }
        addressTypeWork.accountAdded()
    }

    /// A closed wallet takes no type. After this look nobody knows how far a call that fails came.
    private func refuseClosedWallet() async throws {
        do {
            _ = try await onchainBackend.monitoredAddressTypes()
        } catch let error as OnchainWalletNotOpen {
            throw error
        } catch {
            Logger.warn("Failed to read the monitored address types: \(error)")
        }
    }

    /// False only when the wallet says that it does not have the type.
    private func mayBeInWallet(_ addressType: AddressScriptType) async -> Bool {
        do {
            return try await onchainBackend.monitoredAddressTypes().contains(addressType)
        } catch {
            Logger.warn("Failed to read the monitored address types: \(error)")
            return true
        }
    }

    /// False when money came to the type before the node let go of it. The type then stays on, and the node takes it again at
    /// its next start.
    private func stopMonitoring(_ addressType: AddressScriptType, _ isSameWallet: @Sendable () -> Bool) async throws -> Bool {
        addressTypesToMonitor.removeAll { $0 == addressType }
        do {
            try await nodeFollows(enabled: false, isSameWallet) { try await $0.removeMonitoredAddressType(addressType) }
            guard isSameWallet() else { throw CancellationError() }
            guard try await getBalanceForAddressType(addressType) == 0 else {
                guard isSameWallet() else { throw CancellationError() }
                ensureMonitoring(addressType)
                return false
            }
            // A payment can have gone out while the node let go of the type
            try await refuseTypeInUse(addressType)
        } catch {
            guard isSameWallet() else { throw error }
            ensureMonitoring(addressType)
            throw error
        }
        guard isSameWallet() else { throw CancellationError() }
        await takeBack(addressType)
        return true
    }

    /// The coins of an unconfirmed payment count for no balance, and come back when the network drops it.
    private func refuseTypeInUse(_ addressType: AddressScriptType) async throws {
        if let refusal = try await addressTypeWork.spentTypes(onchainBackend).refusal(of: addressType) {
            throw refusal
        }
    }

    /// Turns on again the types that are off while the wallet got coins of them back, asked after each sync. When another
    /// change runs or this one fails, the next sync asks again. A change syncs at its end, so this is not to be awaited by
    /// what follows a sync.
    func monitorReturnedTypes() async {
        tellReturnedTypes()
        guard !isReturningAddressTypes else { return }
        isReturningAddressTypes = true
        defer { isReturningAddressTypes = false }
        let isSameWallet = addressTypeWork.sameWallet()

        let returned: Set<AddressScriptType>
        do {
            returned = try await addressTypeWork.recordedSpentTypes(onchainBackend).returned
        } catch {
            Logger.warn("Could not read which address types got coins back: \(OnchainWalletService.redacted(error))")
            return
        }
        for type in AddressScriptType.allAddressTypes where returned.contains(type) && !addressTypesToMonitor.contains(type) {
            // Checked here, so that a change of the user keeps its own error
            guard isSameWallet(), !isChangingAddressType, !addressTypeWork.isNodeStarting() else { return }
            let change = await setMonitoring(type, enabled: true)
            guard isSameWallet() else { return }
            // A change that failed can leave the type on, when the wallet had loaded it by then
            if change == .done || addressTypesToMonitor.contains(type) {
                untoldAddressTypes.append(type)
                tellReturnedTypes()
            }
        }
    }

    /// Asked after each sync until a toast can be seen.
    private func tellReturnedTypes() {
        guard !untoldAddressTypes.isEmpty, addressTypeWork.showsToasts() else { return }
        let types = untoldAddressTypes
        untoldAddressTypes = []
        // The user can have turned one off meanwhile
        for type in types where addressTypesToMonitor.contains(type) {
            addressTypeWork.tellTypeReturned(type)
        }
    }

    private static let typesFoundToTellKey = "addressTypesFoundToTell"

    /// The types the look turned on while nobody was told. Stored before the setting changes: the look is not repeated for a
    /// type that is on.
    private var typesFoundToTell: [AddressScriptType] {
        get { (defaults.stringArray(forKey: Self.typesFoundToTellKey) ?? []).compactMap(AddressScriptType.from(string:)) }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.typesFoundToTellKey)
            } else {
                defaults.set(newValue.map(\.stringValue), forKey: Self.typesFoundToTellKey)
            }
        }
    }

    /// Once per store of the wallet, after its first complete scan: turns on the types that were off although the wallet has
    /// coins or an unconfirmed payment there, and lets go of the others. An earlier version of the app let them be switched
    /// off beside an open payment. Asked after each sync, after `monitorReturnedTypes`, which has a text of its own. What is
    /// not done here is left to the next sync. Not to be awaited by what follows a sync, as that one.
    func lookAtOffTypes() async {
        guard !isLookingAtOffTypes else { return }
        isLookingAtOffTypes = true
        defer { isLookingAtOffTypes = false }
        tellTypesFound()
        let isSameWallet = addressTypeWork.sameWallet()
        let changes: () -> Bool = { [weak self] in
            guard let self else { return false }
            return isSameWallet() && !isChangingAddressType && !addressTypeWork.isNodeStarting()
        }
        do {
            guard changes(), let look = try await addressTypeWork.offTypesLook() else { return }
            var uses: [(type: AddressScriptType, use: OnchainTypeUse)] = []
            if !look.types.isEmpty {
                let spent: OnchainSpentTypes
                do {
                    spent = try await addressTypeWork.spentTypes(onchainBackend)
                } catch {
                    Logger.warn("Could not read what the open payments spend: \(OnchainWalletService.redacted(error))")
                    spent = OnchainSpentTypes(isComplete: false)
                }
                for type in look.types {
                    let sats = try? await getBalanceForAddressType(type)
                    uses.append((type, sats.map { spent.use(of: type, totalSats: $0) } ?? .unknown))
                }
            }
            let took = look.beganAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0

            let found = uses.filter { $0.use != .none }.map(\.type)
            guard changes() else { return }
            typesFoundToTell += found.filter { !typesFoundToTell.contains($0) }
            for type in found {
                guard changes() else { return }
                _ = await setMonitoring(type, enabled: true)
                guard isSameWallet(), addressTypesToMonitor.contains(type) else { return }
            }
            guard isSameWallet() else { return }
            try await addressTypeWork.endOffTypesLook()
            if uses.isEmpty {
                Logger.info("Looked at no address types")
            } else {
                let types = uses.map(\.type.stringValue).joined(separator: ", ")
                let results = uses.map { "\($0.type.stringValue)=\($0.use.rawValue)" }.joined(separator: ", ")
                Logger.info("Looked at address types '\(types)' in '\(took)' ms: '\(results)'")
            }
            guard isSameWallet() else { return }
            tellTypesFound()
        } catch {
            Logger.warn("The look at the address types that are off is left to the next sync: \(OnchainWalletService.redacted(error))")
        }
    }

    /// Asked after each sync until a toast can be seen. A type that is not on is told when a repeated look turns it on.
    private func tellTypesFound() {
        guard !typesFoundToTell.isEmpty, addressTypeWork.showsToasts() else { return }
        let types = typesFoundToTell.filter(addressTypesToMonitor.contains)
        typesFoundToTell = []
        if !types.isEmpty {
            addressTypeWork.tellTypesFound(types)
        }
    }

    /// The wallet may keep a type nobody asks for: it costs a little more sync and loses nothing.
    private func takeBack(_ addressType: AddressScriptType) async {
        do {
            try await onchainBackend.removeMonitoredAddressType(addressType)
        } catch where Self.isAlreadyInDesiredState(error, enabled: false) {
        } catch {
            Logger.warn("The wallet still monitors \(addressType): \(error)")
        }
    }

    /// A node that does not run reads the setting when it starts. One that began to start during the change may have read it
    /// before. The on-chain wallet has an added type already, so the node takes that one at its next start and nobody waits.
    /// A type goes from the node first: that waits for the start to end, and is refused when it takes too long.
    private func nodeFollows(
        enabled: Bool, _ isSameWallet: @Sendable () -> Bool, _ change: (any OnchainAddressTypeWallet) async throws -> Void
    ) async throws {
        let deadline = ContinuousClock.now + addressTypeWork.nodeStartLimit
        while addressTypeWork.isNodeStarting() {
            if enabled {
                Logger.info("The node starts, and takes the address type at its next start")
                return
            }
            guard ContinuousClock.now < deadline else { throw AddressTypeNodeStarting() }
            // In a task of its own, which a cancelled caller does not cut short
            await Task { try? await Task.sleep(for: .milliseconds(100)) }.value
            guard isSameWallet() else { throw CancellationError() }
        }
        guard addressTypeWork.hasNode() else { return }
        do {
            try await change(addressTypeWork.node)
        } catch where Self.isAlreadyInDesiredState(error, enabled: enabled) || Self.isNodeNotRunning(error) {
            Logger.info("The node needs no change of its address types: \(error)")
        }
    }

    private static func isNodeNotRunning(_ error: Error) -> Bool {
        if case .NotRunning = error as? NodeError ?? (error as? AppError)?.underlyingError as? NodeError {
            return true
        }
        return false
    }

    func ensureMonitoring(_ addressType: AddressScriptType) {
        if !addressTypesToMonitor.contains(addressType) {
            var current = addressTypesToMonitor
            current.append(addressType)
            addressTypesToMonitor = current
        }
    }

    /// Adds the address types the on-chain wallet monitors to the setting. None leaves it, and it stays when they cannot be
    /// read.
    func syncMonitoredTypesFromWallet(_ isSameWallet: @Sendable () -> Bool = { true }) async {
        let monitored: [AddressScriptType]
        do {
            monitored = try await onchainBackend.monitoredAddressTypes()
        } catch {
            Logger.warn("Failed to read the monitored address types: \(error)")
            return
        }
        guard isSameWallet() else { return }
        let combined = Set(monitored).union(addressTypesToMonitor).union([selectedAddressType, .nativeSegwit])
        addressTypesToMonitor = AddressScriptType.allAddressTypes.filter { combined.contains($0) }
    }

    private static let pendingRestoreAddressTypePruneKey = "pendingRestoreAddressTypePrune"

    /// Tracks whether to prune empty address types after restore. Set when the user taps Get Started, or by the import
    /// from React Native; cleared when the prune ended.
    var pendingRestoreAddressTypePrune: Bool {
        get { UserDefaults.standard.bool(forKey: Self.pendingRestoreAddressTypePruneKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.pendingRestoreAddressTypePruneKey) }
    }

    /// After restore, disables monitoring for address types with zero balance. Native SegWit, which Lightning needs, and
    /// the selected type stay, and every type while the node has a channel or money of a closed one on its way. Answers whether
    /// it looked at every type and an open payment kept none on, so that it need not run again.
    @discardableResult
    func pruneEmptyAddressTypesAfterRestore(using backend: (any OnchainBackend)? = nil) async -> Bool {
        guard !isChangingAddressType, !addressTypeWork.isNodeStarting(), addressTypeWork.isDoneWithChannels() else { return false }

        let isSameWallet = addressTypeWork.sameWallet()
        let onchainBackend = backend ?? onchainBackend
        guard await (try? addressTypeWork.isHistoryComplete()) == true else { return false }
        do {
            // The money of the last channel may have arrived since the last sync. The first one can join a sync that
            // already runs, so only the second surely began after the node was done
            try await onchainBackend.sync()
            try await onchainBackend.sync()
        } catch {
            Logger.warn("Address types stay for now, the sync before their cleanup failed: \(error)")
            return false
        }
        // Asked again right before the balances: the syncs can have taken long
        guard isSameWallet(), addressTypeWork.isDoneWithChannels(),
              await (try? addressTypeWork.isHistoryComplete()) == true else { return false }
        var empty: Set<AddressScriptType> = []
        var didReadAll = true

        for type in addressTypesToMonitor where type != .nativeSegwit {
            do {
                let balance = try await onchainBackend.balance(account: OnchainAccount(addressType: type))
                if balance.totalSats == 0 {
                    empty.insert(type)
                }
            } catch {
                Logger.warn("Could not check balance for \(type), keeping monitored: \(error)")
                // Don't disable on error - fail safe
                didReadAll = false
            }
        }

        do {
            let spent = try await addressTypeWork.spentTypes(onchainBackend)
            let inUse = empty.filter { $0 != selectedAddressType && spent.refusal(of: $0) != nil }
            empty.subtract(inUse)
            // Once their payments are settled, a later cleanup takes them
            didReadAll = didReadAll && inUse.isEmpty
        } catch {
            Logger.warn("Address types stay for now, the unconfirmed payments could not be read: \(OnchainWalletService.redacted(error))")
            return false
        }

        // The user can have changed the types while the balances were read: only the empty ones leave the list as it is now
        guard !Task.isCancelled, !isChangingAddressType, isSameWallet(), addressTypeWork.isDoneWithChannels() else { return false }
        do {
            // No change of the user begins until the types are removed. The sync after it has no time limit
            isChangingAddressType = true
            defer { endAddressTypeChange(isSameWallet) }
            empty.remove(selectedAddressType)
            let toRemove = addressTypesToMonitor.filter(empty.contains)
            var newMonitored = addressTypesToMonitor.filter { !empty.contains($0) }
            if !newMonitored.contains(.nativeSegwit) {
                newMonitored.append(.nativeSegwit)
            }
            guard newMonitored != addressTypesToMonitor else { return didReadAll }

            addressTypesToMonitor = newMonitored
            for type in toRemove {
                do {
                    try await nodeFollows(enabled: false, isSameWallet) { try await $0.removeMonitoredAddressType(type) }
                    guard isSameWallet() else { return false }
                    // As in `stopMonitoring`
                    let balance = try await onchainBackend.balance(account: OnchainAccount(addressType: type))
                    guard isSameWallet() else { return false }
                    // The setting can have got the type back meanwhile
                    guard balance.totalSats == 0, type != selectedAddressType, !addressTypesToMonitor.contains(type) else {
                        ensureMonitoring(type)
                        continue
                    }
                    let isInUse = try await addressTypeWork.spentTypes(onchainBackend).refusal(of: type) != nil
                    guard isSameWallet() else { return false }
                    guard !isInUse, !addressTypesToMonitor.contains(type) else {
                        ensureMonitoring(type)
                        didReadAll = didReadAll && !isInUse
                        continue
                    }
                } catch {
                    guard isSameWallet() else { return false }
                    Logger.error(
                        "The wallet keeps address type \(type), which the node keeps or whose balance is unknown: "
                            + OnchainWalletService.redacted(error)
                    )
                    Logger.debug("The wallet keeps address type \(type): \(error)")
                    ensureMonitoring(type)
                    didReadAll = false
                    continue
                }
                do {
                    try await onchainBackend.removeMonitoredAddressType(type)
                } catch {
                    Logger.error("Failed to remove address type \(type) from monitor: \(error)")
                }
                guard isSameWallet() else { return false }
            }
        }
        do {
            try await onchainBackend.sync()
            Logger.info(
                "Pruned empty address types after restore: \(addressTypesToMonitor.map(\.stringValue).joined(separator: ","))",
                context: "SettingsViewModel"
            )
        } catch {
            Logger.error("Failed to sync after prune: \(error)")
        }
        return didReadAll && isSameWallet()
    }

    /// Native SegWit monitoring is required to detect delayed Blocktank refund payments.
    func isRequiredRefundAddressType(_ addressType: AddressScriptType) -> Bool {
        addressType == .nativeSegwit
    }

    var selectedAddressType: AddressScriptType {
        get {
            AddressType.fromStorage(_selectedAddressType)
        }
        set {
            _selectedAddressType = newValue.stringValue
        }
    }

    /// A wipe does not wait for this. Once one began, nothing is stored any more: the address and the type would be
    /// those of the wiped wallet, shown for the next one.
    func updateAddressType(_ addressType: AddressScriptType, wallet: WalletViewModel? = nil) async -> AddressTypeChange {
        guard !isChangingAddressType else {
            lastAddressTypeError = AddressTypeChangeRunning()
            return .failed
        }
        guard addressType != selectedAddressType else { return .done }
        let isSameWallet = addressTypeWork.sameWallet()
        guard isSameWallet() else { return .stopped }

        let change = await selectAddressType(addressType, wallet: wallet, isSameWallet)
        if change == .done {
            owesAddressOfSelectedType = true
            // The primary type is already changed, so a failed sync only delays balances.
            do {
                try await onchainBackend.sync()
            } catch {
                Logger.warn("Set primary address type to \(addressType) but sync failed: \(error)")
            }
        }
        // Another change of the selected type that began during the sync does the rest when it ends, also when it fails
        guard !isSelectingAddressType else { return isSameWallet() ? change : .stopped }
        if isSameWallet(), owesAddressOfSelectedType {
            await generateAndUpdateAddress(addressType: selectedAddressType, wallet: wallet, isSameWallet: isSameWallet)
        }
        if !isSelectingAddressType {
            wallet?.setReceiveAddressTypeChanging(false)
        }
        guard change == .done else { return change }
        guard isSameWallet() else { return .stopped }

        wallet?.syncState()
        return .done
    }

    /// The part of the change that no other one may run beside. The sync after it has no time limit.
    private func selectAddressType(
        _ addressType: AddressScriptType, wallet: WalletViewModel?, _ isSameWallet: @escaping @Sendable () -> Bool
    ) async -> AddressTypeChange {
        isChangingAddressType = true
        isSelectingAddressType = true
        lastAddressTypeError = nil
        wallet?.setReceiveAddressTypeChanging(true)
        defer { endAddressTypeChange(isSameWallet) }
        guard !refusesAddressTypeChange() else { return .failed }

        let previousSelectedAddressType = selectedAddressType
        let previousAddressTypesToMonitor = addressTypesToMonitor
        let previousOnchainAddress = UserDefaults.standard.string(forKey: "onchainAddress") ?? ""
        let previousBip21 = UserDefaults.standard.string(forKey: "bip21") ?? ""

        do {
            try await refuseClosedWallet()
        } catch {
            guard isSameWallet() else { return .stopped }
            lastAddressTypeError = error
            return .failed
        }
        guard isSameWallet() else { return .stopped }

        var keepsNewType = false

        do {
            do {
                try await onchainBackend.setPrimaryAddressType(addressType)
                guard isSameWallet() else { return .stopped }
                selectedAddressType = addressType
                // The old one too: the app may end before the node followed, and the next open reads the list
                ensureMonitoring(previousSelectedAddressType)
                ensureMonitoring(addressType)
                try await nodeFollows(enabled: true, isSameWallet) { try await $0.setPrimaryAddressType(addressType) }
            } catch {
                guard isSameWallet() else { throw error }
                keepsNewType = await selectAgain(previousSelectedAddressType, keeping: addressType, isSameWallet)
                throw error
            }
        } catch {
            Logger.error("Failed to set primary address type: \(error)")
            guard isSameWallet() else { return .stopped }
            lastAddressTypeError = error
            selectedAddressType = previousSelectedAddressType
            ensureMonitoring(previousSelectedAddressType)
            if !previousAddressTypesToMonitor.contains(addressType) {
                if keepsNewType {
                    ensureMonitoring(addressType)
                    addressTypeWork.accountAdded()
                } else {
                    addressTypesToMonitor.removeAll { $0 == addressType }
                }
            }
            UserDefaults.standard.set(previousOnchainAddress, forKey: "onchainAddress")
            UserDefaults.standard.set(previousBip21, forKey: "bip21")
            if let wallet {
                wallet.onchainAddress = previousOnchainAddress
                wallet.bip21 = previousBip21
            }
            wallet?.syncState()
            return .failed
        }

        guard isSameWallet() else { return .stopped }
        if !previousAddressTypesToMonitor.contains(addressType) {
            addressTypeWork.accountAdded()
        }
        await syncMonitoredTypesFromWallet(isSameWallet)
        return isSameWallet() ? .done : .stopped
    }

    /// After a change that failed. The new type is not taken out of the wallet: a payment that was sent meanwhile, or is
    /// still being made, can have its change there. False only when the wallet surely does not have it.
    private func selectAgain(
        _ previous: AddressScriptType, keeping addressType: AddressScriptType, _ isSameWallet: @Sendable () -> Bool
    ) async -> Bool {
        do {
            try await onchainBackend.setPrimaryAddressType(previous)
        } catch {
            // The next open sets the type the settings name
            Logger.error("Failed to select the previous address type again: \(error)")
            return true
        }
        guard isSameWallet() else { return false }
        return await mayBeInWallet(addressType)
    }

    private func generateAndUpdateAddress(
        addressType: AddressScriptType, wallet: WalletViewModel?, isSameWallet: @escaping @Sendable () -> Bool
    ) async {
        do {
            let newAddress = try await addressTypeWork.newAddress(addressType, isSameWallet)
            guard isSameWallet(), selectedAddressType == addressType else { return }
            guard addressType.matchesAddressFormat(newAddress, network: Env.network) else {
                Logger.error("Generated address did not match expected format for \(addressType.stringValue)")
                return
            }
            UserDefaults.standard.set(newAddress, forKey: "onchainAddress")
            if let wallet {
                wallet.onchainAddress = newAddress
                wallet.bip21 = "bitcoin:\(newAddress)"
            }
            // A change that runs now puts the address back that it began with when it fails
            owesAddressOfSelectedType = isSelectingAddressType
        } catch {
            Logger.error("Failed to generate new address: \(error)")
            guard isSameWallet(), selectedAddressType == addressType else { return }
            // Still owed: a type that was just added can refuse until its look has ended, and a change that syncs now asks again
            UserDefaults.standard.set("", forKey: "onchainAddress")
            if let wallet {
                wallet.onchainAddress = ""
            }
        }
    }

    // MARK: - RGS URL Validation

    private nonisolated static let rgsUrlRegex = try? NSRegularExpression(
        pattern: URLValidationPattern.rgsServerUrl,
        options: .caseInsensitive
    )

    nonisolated func isValidRgsUrl(_ url: String) -> Bool {
        // Allow empty URL (disables RGS)
        if url.isEmpty {
            return true
        }

        // Check if URL is valid
        guard let urlObj = URL(string: url) else {
            return false
        }

        // Must be HTTPS
        guard urlObj.scheme == "https" else {
            return false
        }

        // Must have a host, and reject over-long hosts before running the regex
        guard let host = urlObj.host, host.count <= URLValidationPattern.maxHostLength else {
            return false
        }

        // Allow localhost in development mode
        if Env.isDebug && url.contains("localhost") {
            return true
        }

        guard let regex = Self.rgsUrlRegex else {
            return false
        }
        let range = NSRange(location: 0, length: url.utf16.count)
        return regex.firstMatch(in: url, options: [], range: range) != nil
    }

    // MARK: - Backup/Restore

    /// Gets all settings from UserDefaults as a dictionary for backup
    func getSettingsDictionary() -> [String: Any] {
        var dict: [String: Any] = [:]

        for (key, type) in SettingsBackupConfig.settingsKeyTypes {
            guard defaults.object(forKey: key) != nil else { continue }

            let value: Any?
            switch type {
            case let .string(optional):
                if let stringValue = defaults.string(forKey: key) {
                    value = stringValue
                } else if !optional {
                    value = ""
                } else {
                    value = nil
                }
            case .bool:
                value = defaults.bool(forKey: key)
            case let .double(optional, minValue):
                let doubleValue = defaults.double(forKey: key)
                if doubleValue > minValue {
                    value = doubleValue
                } else if !optional {
                    value = doubleValue
                } else {
                    value = nil
                }
            case let .int(optional, minValue):
                let intValue = defaults.integer(forKey: key)
                if intValue > minValue {
                    value = intValue
                } else if !optional {
                    value = intValue
                } else {
                    value = nil
                }
            case let .stringArray(optional):
                if let arrayValue = defaults.stringArray(forKey: key), !arrayValue.isEmpty {
                    value = arrayValue
                } else if !optional {
                    value = []
                } else {
                    value = nil
                }
            }

            if let value {
                if key == "coinSelectionMethod", let methodString = value as? String {
                    let coinSelectAuto = methodString == "autopilot"
                    dict["coinSelectAuto"] = coinSelectAuto
                } else if key == "coinSelectionAlgorithm", let algorithmString = value as? String {
                    let androidPreference = SettingsBackupConfig.convertAlgorithm(algorithmString, toAndroid: true)
                    dict["coinSelectPreference"] = androidPreference
                } else {
                    let androidKey = SettingsBackupConfig.iosToAndroidFieldMapping[key] ?? key
                    if key == "quickpayAmount" || key == "quickpayDailyLimitMultiplier", let doubleValue = value as? Double {
                        dict[androidKey] = Int(doubleValue)
                    } else {
                        dict[androidKey] = value
                    }
                }
            }
        }

        if let customServer = electrumConfigService.getCustomServerForBackup() {
            dict["electrumServer"] = customServer.fullUrl
        }

        let rgsServerUrl = rgsConfigService.getCurrentServerUrl()
        if !rgsServerUrl.isEmpty {
            dict["rgsServerUrl"] = rgsServerUrl
        }

        dict["isDevModeEnabled"] = Env.isDebug && Env.network != .bitcoin

        return dict
    }

    /// Parses Electrum server URL from backup format (handles various formats)
    private func parseElectrumServerUrlForRestore(_ urlString: String) -> ElectrumServer? {
        if !urlString.hasPrefix("http://") && !urlString.hasPrefix("https://") && !urlString.hasPrefix("tcp://") && !urlString.hasPrefix("ssl://") {
            let parts = urlString.split(separator: ":")
            guard parts.count >= 2 else { return nil }

            let host = String(parts[0])
            let port = String(parts[1])
            let shortProtocol = parts.count > 2 ? String(parts[2]) : nil

            let protocolType: ElectrumProtocol = if let shortProtocol {
                shortProtocol == "s" ? .ssl : .tcp
            } else {
                electrumConfigService.getProtocolForPort(port)
            }

            return ElectrumServer(host: host, portString: port, protocolType: protocolType)
        }

        if urlString.hasPrefix("tcp://") || urlString.hasPrefix("ssl://") {
            let withoutProtocol = String(urlString.dropFirst(6)) // Remove "ssl://" or "tcp://"
            let parts = withoutProtocol.split(separator: ":")
            guard parts.count >= 2 else { return nil }

            let host = String(parts[0])
            let port = String(parts[1])
            let protocolType: ElectrumProtocol = urlString.hasPrefix("ssl://") ? .ssl : .tcp

            return ElectrumServer(host: host, portString: port, protocolType: protocolType)
        }

        guard let url = URL(string: urlString) else { return nil }

        let host = url.host ?? ""
        let port = (url.port ?? 0) > 0 ? String(url.port ?? 0) : (url.scheme == "https" ? "443" : "80")
        let protocolType: ElectrumProtocol = url.scheme == "https" ? .ssl : .tcp

        return ElectrumServer(host: host, portString: port, protocolType: protocolType)
    }

    /// Reads a string setting in either app's form: bitkit-android writes `addressTypesToMonitor` as an array and
    /// enums by their Kotlin names, such as `BITCOIN` and `MODERN`.
    nonisolated static func iosSettingString(_ value: Any, forKey key: String) -> String? {
        if let values = value as? [String] {
            return values.joined(separator: ",")
        }
        guard let string = value as? String else { return nil }
        switch key {
        case "primaryDisplay":
            return [PrimaryDisplay.bitcoin, .fiat].first { $0.rawValue.caseInsensitiveCompare(string) == .orderedSame }?.rawValue ?? string
        case "defaultTransactionSpeed":
            return string == "medium" ? TransactionSpeed.normal.rawValue : string
        case "bitcoinDisplayUnit":
            return BitcoinDisplayUnit.allCases.first { $0.rawValue.caseInsensitiveCompare(string) == .orderedSame }?.rawValue ?? string
        default:
            return string
        }
    }

    /// Writes a SETTINGS backup from either app into `defaults` under the iOS keys and value forms.
    nonisolated static func writeRestoredSettings(_ dict: [String: Any], to defaults: UserDefaults) {
        if let coinSelectAuto = dict["coinSelectAuto"] as? Bool {
            let methodString = coinSelectAuto ? "autopilot" : "manual"
            defaults.set(methodString, forKey: "coinSelectionMethod")
        }

        if let coinSelectPreference = dict["coinSelectPreference"] as? String {
            let iosAlgorithm = SettingsBackupConfig.convertAlgorithm(coinSelectPreference, toAndroid: false)
            defaults.set(iosAlgorithm, forKey: "coinSelectionAlgorithm")
        }

        for (iosKey, type) in SettingsBackupConfig.settingsKeyTypes {
            if iosKey == "coinSelectionMethod" || iosKey == "coinSelectionAlgorithm" {
                continue
            }

            let androidKey = SettingsBackupConfig.iosToAndroidFieldMapping[iosKey] ?? iosKey
            guard let value = dict[androidKey] ?? dict[iosKey] else {
                defaults.removeObject(forKey: iosKey)
                continue
            }

            switch type {
            case .string:
                if let stringValue = Self.iosSettingString(value, forKey: iosKey) {
                    defaults.set(stringValue, forKey: iosKey)
                }
            case .bool:
                if let boolValue = value as? Bool {
                    defaults.set(boolValue, forKey: iosKey)
                }
            case .double:
                if let doubleValue = value as? Double {
                    defaults.set(doubleValue, forKey: iosKey)
                } else if let intValue = value as? Int {
                    defaults.set(Double(intValue), forKey: iosKey)
                } else if let longValue = value as? Int64 {
                    defaults.set(Double(longValue), forKey: iosKey)
                }
            case .int:
                if let intValue = value as? Int {
                    defaults.set(intValue, forKey: iosKey)
                } else if let doubleValue = value as? Double {
                    defaults.set(Int(doubleValue), forKey: iosKey)
                }
            case .stringArray:
                if let arrayValue = value as? [String] {
                    defaults.set(arrayValue, forKey: iosKey)
                }
            }
        }
    }

    /// Restores settings dictionary to UserDefaults
    func restoreSettingsDictionary(_ dict: [String: Any]) {
        Self.writeRestoredSettings(dict, to: defaults)

        // Older backups carry the default of their time; a retired or current default restores as no custom server.
        if let electrumServerUrl = dict["electrumServer"] as? String, !electrumServerUrl.isEmpty,
           let server = parseElectrumServerUrlForRestore(electrumServerUrl),
           !electrumConfigService.isRetiredDefault(server),
           !electrumConfigService.isDefault(server)
        {
            electrumConfigService.saveServerConfig(server)
        } else {
            electrumConfigService.clearStoredServer()
        }
        electrumCurrentServer = electrumConfigService.getCurrentServer()

        if let rgsServerUrl = dict["rgsServerUrl"] as? String, !rgsServerUrl.isEmpty {
            rgsConfigService.saveServerUrl(rgsServerUrl)
        }

        syncAppStorageFromDefaults()
        ensureMonitoring(.nativeSegwit)

        let restoredMonitored = addressTypesToMonitor
        let restoredPrimary = selectedAddressType
        restoredMonitoredTypesFromBackup = restoredMonitored.count > 1
            || (restoredMonitored.count == 1 && restoredMonitored.first != restoredPrimary)

        Logger.debug(
            "Restored settings: selectedAddressType=\(_selectedAddressType), addressTypesToMonitor=\(_addressTypesToMonitor), fromBackup=\(restoredMonitoredTypesFromBackup)",
            context: "SettingsRestore"
        )
    }

    /// Re-read UserDefaults into @AppStorage properties after a direct defaults write.
    private func syncAppStorageFromDefaults() {
        usdtPreference = UsdtPreference(rawValue: defaults.string(forKey: UsdtPreference.key) ?? "") ?? .undecided
        _swipeBalanceToHide = defaults.object(forKey: "swipeBalanceToHide") as? Bool ?? true
        defaultTransactionSpeed = TransactionSpeed(rawValue: defaults.string(forKey: "defaultTransactionSpeed") ?? "")
        hideBalance = defaults.bool(forKey: "hideBalance")
        hideBalanceOnOpen = defaults.bool(forKey: "hideBalanceOnOpen")
        readClipboard = defaults.bool(forKey: "readClipboard")
        warnWhenSendingOver100 = defaults.bool(forKey: "warnWhenSendingOver100")
        reloadQuickpaySettingsFromDefaults()
        enableNearbyPayments = defaults.object(forKey: "enableNearbyPayments") as? Bool ?? true
        enableNotifications = defaults.bool(forKey: "enableNotifications")
        requirePinForPayments = defaults.bool(forKey: "requirePinForPayments")
        useBiometrics = defaults.bool(forKey: "useBiometrics")
        showWidgets = defaults.object(forKey: "showWidgets") as? Bool ?? true
        _coinSelectionMethod = defaults.string(forKey: "coinSelectionMethod") ?? CoinSelectionMethod.autopilot.rawValue
        _coinSelectionAlgorithm = defaults.string(forKey: "coinSelectionAlgorithm") ?? OnchainCoinSelection.branchAndBound.stringValue
        _selectedAddressType = defaults.string(forKey: "selectedAddressType") ?? "nativeSegwit"
        _addressTypesToMonitor = defaults.string(forKey: "addressTypesToMonitor") ?? "nativeSegwit"
    }

    /// Gets the current app cache data for backup
    func getAppCacheData() -> AppCacheData {
        let spend = QuickPaySpendStore.shared.backupSnapshot()
        return AppCacheData(
            hasSeenContactsIntro: defaults.bool(forKey: "hasSeenContactsIntro"),
            hasSeenProfileIntro: defaults.bool(forKey: "hasSeenProfileIntro"),
            hasSeenNotificationsIntro: defaults.bool(forKey: "hasSeenNotificationsIntro"),
            hasSeenQuickpayIntro: defaults.bool(forKey: "hasSeenQuickpayIntro"),
            hasSeenShopIntro: defaults.bool(forKey: "hasSeenShopIntro"),
            hasSeenTransferIntro: defaults.bool(forKey: "hasSeenTransferIntro"),
            hasSeenTransferToSpendingIntro: defaults.bool(forKey: "hasSeenTransferToSpendingIntro"),
            hasSeenTransferToSavingsIntro: defaults.bool(forKey: "hasSeenTransferToSavingsIntro"),
            hasSeenWidgetsIntro: defaults.bool(forKey: "hasSeenWidgetsIntro"),
            hasDismissedWidgetsOnboardingHint: defaults.bool(forKey: "hasDismissedWidgetsOnboardingHint"),
            appUpdateIgnoreTimestamp: defaults.double(forKey: "appUpdateIgnoreTimestamp"),
            backupIgnoreTimestamp: defaults.double(forKey: "backupIgnoreTimestamp"),
            highBalanceIgnoreCount: defaults.integer(forKey: "highBalanceIgnoreCount"),
            highBalanceIgnoreTimestamp: defaults.double(forKey: "highBalanceIgnoreTimestamp"),
            dismissedSuggestions: defaults.stringArray(forKey: "dismissedSuggestions") ?? [],
            lastUsedTags: defaults.stringArray(forKey: "lastUsedTags") ?? [],
            quickPayLedger: spend,
            detachedActivityContacts: CoreService.shared.activity.detachedContactsBackupSnapshot(),
            sparkExitNextFundingIndexes: SparkExitFundingIndexes.backup(defaults)
        )
    }

    /// Restores app cache data from backup
    func restoreAppCacheData(_ cache: AppCacheData) {
        if let address = cache.onchainAddress, !address.isEmpty {
            var addresses = Set(defaults.stringArray(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey) ?? [])
            addresses.insert(address)
            defaults.set(addresses.sorted(), forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey)
        }

        defaults.set(cache.hasSeenContactsIntro, forKey: "hasSeenContactsIntro")
        defaults.set(cache.hasSeenProfileIntro, forKey: "hasSeenProfileIntro")
        defaults.set(cache.hasSeenNotificationsIntro, forKey: "hasSeenNotificationsIntro")
        defaults.set(cache.hasSeenQuickpayIntro, forKey: "hasSeenQuickpayIntro")
        defaults.set(cache.hasSeenShopIntro, forKey: "hasSeenShopIntro")
        defaults.set(cache.hasSeenTransferIntro, forKey: "hasSeenTransferIntro")
        defaults.set(cache.hasSeenTransferToSpendingIntro, forKey: "hasSeenTransferToSpendingIntro")
        defaults.set(cache.hasSeenTransferToSavingsIntro, forKey: "hasSeenTransferToSavingsIntro")
        defaults.set(cache.hasSeenWidgetsIntro, forKey: "hasSeenWidgetsIntro")
        defaults.set(cache.hasDismissedWidgetsOnboardingHint, forKey: "hasDismissedWidgetsOnboardingHint")
        defaults.set(cache.appUpdateIgnoreTimestamp, forKey: "appUpdateIgnoreTimestamp")
        defaults.set(cache.backupIgnoreTimestamp, forKey: "backupIgnoreTimestamp")
        defaults.set(cache.highBalanceIgnoreCount, forKey: "highBalanceIgnoreCount")
        defaults.set(cache.highBalanceIgnoreTimestamp, forKey: "highBalanceIgnoreTimestamp")
        defaults.set(cache.dismissedSuggestions, forKey: "dismissedSuggestions")
        defaults.set(cache.lastUsedTags, forKey: "lastUsedTags")
        QuickPaySpendStore.shared.restoreFromBackup(ledger: cache.quickPayLedger)
        CoreService.shared.activity.restoreDetachedContacts(cache.detachedActivityContacts)
        SparkExitFundingIndexes.restore(cache.sparkExitNextFundingIndexes, into: defaults)
    }

    /// Takes from a cache merged with another device's copy only the fields the shared merge rules merge: intros seen,
    /// the later ignore times, dismissed suggestions and the higher Spark exit funding counters. The rest stays this
    /// device's own. Returns whether anything changed.
    func mergeAppCacheData(_ merged: AppCacheData) -> Bool {
        var changed = false
        let flags = [
            ("hasSeenContactsIntro", merged.hasSeenContactsIntro),
            ("hasSeenProfileIntro", merged.hasSeenProfileIntro),
            ("hasSeenNotificationsIntro", merged.hasSeenNotificationsIntro),
            ("hasSeenQuickpayIntro", merged.hasSeenQuickpayIntro),
            ("hasSeenShopIntro", merged.hasSeenShopIntro),
            ("hasSeenTransferIntro", merged.hasSeenTransferIntro),
            ("hasSeenTransferToSpendingIntro", merged.hasSeenTransferToSpendingIntro),
            ("hasSeenTransferToSavingsIntro", merged.hasSeenTransferToSavingsIntro),
            ("hasSeenWidgetsIntro", merged.hasSeenWidgetsIntro),
            ("hasDismissedWidgetsOnboardingHint", merged.hasDismissedWidgetsOnboardingHint),
        ]
        for (key, value) in flags where value && !defaults.bool(forKey: key) {
            defaults.set(true, forKey: key)
            changed = true
        }
        let timestamps = [
            ("appUpdateIgnoreTimestamp", merged.appUpdateIgnoreTimestamp),
            ("backupIgnoreTimestamp", merged.backupIgnoreTimestamp),
            ("highBalanceIgnoreTimestamp", merged.highBalanceIgnoreTimestamp),
        ]
        for (key, value) in timestamps where value > defaults.double(forKey: key) {
            defaults.set(value, forKey: key)
            changed = true
        }
        if merged.highBalanceIgnoreCount > defaults.integer(forKey: "highBalanceIgnoreCount") {
            defaults.set(merged.highBalanceIgnoreCount, forKey: "highBalanceIgnoreCount")
            changed = true
        }
        let dismissed = defaults.stringArray(forKey: "dismissedSuggestions") ?? []
        let addedSuggestions = merged.dismissedSuggestions.filter { !dismissed.contains($0) }
        if !addedSuggestions.isEmpty {
            defaults.set(dismissed + addedSuggestions, forKey: "dismissedSuggestions")
            SuggestionsManager.dismissedMerged.send()
            changed = true
        }
        if SparkExitFundingIndexes.raise(merged.sparkExitNextFundingIndexes ?? [:], into: defaults) {
            changed = true
        }
        return changed
    }
}
