import Combine
import Foundation
import LDKNode
import SwiftUI
import UserNotifications

/// Avoids conflict with AddressViewer.AddressType
typealias AddressScriptType = LDKNode.AddressType

enum CoinSelectionMethod: String, CaseIterable {
    case manual
    case autopilot
}

enum QuickpaySettingChange: Equatable {
    case enabled(Bool)
    case amount(Double)
    case dailyLimitMultiplier(Double)
}

extension CoinSelectionAlgorithm {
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

    static func from(stringValue: String) -> CoinSelectionAlgorithm {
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

    @Published private(set) var isChangingAddressType = false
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

    // RGS Server Settings
    @Published var rgsServerUrl: String = ""
    @Published var rgsIsLoading: Bool = false
    @Published var rgsUrlIsValid: Bool = false
    private var rgsValidationCancellable: AnyCancellable?
    private(set) var serverConnectionGeneration = UUID()
    private var serverConnectionTasks: [UUID: Task<Void, Never>] = [:]
    private var isWipingServerSettings = false

    // Services
    let lightningService: LightningService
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
        setupRgsValidationDebounce()
    }

    private func setupRgsValidationDebounce() {
        rgsValidationCancellable = $rgsServerUrl
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .receive(on: DispatchQueue.global(qos: .userInitiated))
            .map { [weak self] url in self?.isValidRgsUrl(url) ?? false }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isValid in self?.rgsUrlIsValid = isValid }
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
        ignoresSwitchUnitToast = false
        ignoresHideBalanceToast = false
        requirePinForPayments = false
        useBiometrics = false
        showWidgets = true
        _coinSelectionMethod = CoinSelectionMethod.autopilot.rawValue
        _coinSelectionAlgorithm = CoinSelectionAlgorithm.branchAndBound.stringValue
        _selectedAddressType = "nativeSegwit"
        _addressTypesToMonitor = "nativeSegwit"
        pinEnabled = false
        isChangingAddressType = false
        lastAddressTypeError = nil
        restoredMonitoredTypesFromBackup = false

        loadElectrumSettings()
        electrumIsConnected = false
        electrumIsLoading = false

        rgsValidationCancellable?.cancel()
        loadRgsSettings()
        rgsIsLoading = false
        rgsUrlIsValid = false
        setupRgsValidationDebounce()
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
        rgsIsLoading = false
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
            setUsdtPreference(.enabled)
        }
    }

    /// Turns USDT on, or off where none of it can be left.
    func switchUsdt(on isOn: Bool, wallet: UsdtWalletManager) async throws {
        if !isOn {
            try await wallet.checkCanDisable()
        }
        setUsdtPreference(isOn ? .enabled : .disabled)
    }

    /// Turns USDT on or off. The public endpoints read the setting when they sync, so one that changes it syncs them, and
    /// the USDT endpoint is published or withdrawn now.
    func setUsdtPreference(_ preference: UsdtPreference) {
        let wasEnabled = isUsdtEnabled
        usdtPreference = preference
        guard isUsdtEnabled != wasEnabled else { return }
        Task.detached { await PaykitWalletService.shared.syncPublicEndpoints() }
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

    var rgsHasEdited: Bool {
        let formUrl = rgsServerUrl.trimmingCharacters(in: .whitespaces)
        let currentUrl = rgsConfigService.getCurrentServerUrl()
        return formUrl != currentUrl
    }

    var rgsCanConnect: Bool {
        let formUrl = rgsServerUrl.trimmingCharacters(in: .whitespaces)
        return rgsHasEdited && !formUrl.isEmpty && rgsUrlIsValid
    }

    var rgsCanReset: Bool {
        let formUrl = rgsServerUrl.trimmingCharacters(in: .whitespaces)
        let defaultUrl = rgsConfigService.getDefaultServerUrl()
        return formUrl != defaultUrl
    }

    /// Widget Settings
    @AppStorage("showWidgets") var showWidgets: Bool = true

    // Coin Selection Settings
    @AppStorage("coinSelectionMethod") private var _coinSelectionMethod: String = CoinSelectionMethod.autopilot.rawValue
    @AppStorage("coinSelectionAlgorithm") private var _coinSelectionAlgorithm: String = CoinSelectionAlgorithm.branchAndBound.stringValue

    var coinSelectionMethod: CoinSelectionMethod {
        get {
            CoinSelectionMethod(rawValue: _coinSelectionMethod) ?? .autopilot
        }
        set {
            _coinSelectionMethod = newValue.rawValue
        }
    }

    var coinSelectionAlgorithm: CoinSelectionAlgorithm {
        get {
            CoinSelectionAlgorithm.from(stringValue: _coinSelectionAlgorithm)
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
        LDKNode.AddressType.parseCommaSeparated(string)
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
        let balance = try await lightningService.getBalanceForAddressType(addressType)
        return balance.totalSats
    }

    /// ldk-node can commit an address-type change and still surface a timeout. Re-running the
    /// change then reports the node is already in the desired state, which is not a failure —
    /// treating it as one strands the persisted list permanently out of sync with the node.
    private static func nodeAlreadyInDesiredState(_ error: Error, enabled: Bool) -> Bool {
        guard let nodeError = error as? NodeError ?? (error as? AppError)?.underlyingError as? NodeError else {
            return false
        }

        switch nodeError {
        case .AddressTypeAlreadyMonitored: return enabled
        case .AddressTypeNotMonitored: return !enabled
        default: return false
        }
    }

    /// - Parameters:
    ///   - balance: Reads the balance of the type to switch off. Defaults to the node's.
    ///   - changeOnNode: Has the node begin or stop watching the type. Defaults to the running node.
    func setMonitoring(
        _ addressType: AddressScriptType, enabled: Bool, wallet: WalletViewModel? = nil,
        balance: ((AddressScriptType) async throws -> UInt64)? = nil, changeOnNode: (() async throws -> Void)? = nil
    ) async -> Bool {
        guard !isChangingAddressType, enabled || addressType != .nativeSegwit else { return false }

        isChangingAddressType = true
        lastAddressTypeError = nil
        defer { isChangingAddressType = false }

        // Another device's backup may add types during each wait, so only this one enters or leaves the list as it is then.
        if enabled {
            if !isMonitoring(addressType) {
                do {
                    if let changeOnNode {
                        try await changeOnNode()
                    } else {
                        try await lightningService.addAddressTypeToMonitor(addressType)
                    }
                } catch {
                    guard Self.nodeAlreadyInDesiredState(error, enabled: true) else {
                        Logger.error("Failed to add address type to monitor: \(error)")
                        lastAddressTypeError = error
                        return false
                    }
                    Logger.info("Node already monitors \(addressType); adding it to the persisted list")
                }
                ensureMonitoring(addressType)

                // A newly monitored type's reserved addresses may lie past its gap limit, as after a restore: revealed first,
                // the sync below sees their funds.
                await ReceiveAddressReservationStore.revealReservedForWallet()
                // The type is monitored at this point, so a failed sync only delays balances.
                do {
                    try await lightningService.sync()
                } catch {
                    Logger.warn("Added \(addressType) to monitoring but sync failed: \(error)")
                }
            }
        } else {
            if addressType == selectedAddressType {
                return false
            }

            do {
                let balance = if let balance {
                    try await balance(addressType)
                } else {
                    try await getBalanceForAddressType(addressType)
                }
                if balance > 0 {
                    return false
                }
            } catch {
                Logger.error("Failed to check balance for \(addressType), preventing disable: \(error)")
                lastAddressTypeError = error
                return false
            }

            addressTypesToMonitor.removeAll { $0 == addressType }

            do {
                if let changeOnNode {
                    try await changeOnNode()
                } else {
                    try await lightningService.removeAddressTypeFromMonitor(addressType)
                }
            } catch {
                guard Self.nodeAlreadyInDesiredState(error, enabled: false) else {
                    Logger.error("Failed to remove address type from monitor: \(error)")
                    lastAddressTypeError = error
                    ensureMonitoring(addressType)
                    return false
                }
                Logger.info("Node already stopped monitoring \(addressType); keeping it out of the persisted list")
            }
            // A public on-chain endpoint of this type would no longer be watched, so a new one is published.
            Task.detached { await PaykitWalletService.shared.syncPublicEndpoints() }

            // The type is no longer monitored at this point, so a failed sync only delays balances.
            do {
                try await lightningService.sync()
            } catch {
                Logger.warn("Removed \(addressType) from monitoring but sync failed: \(error)")
            }
        }

        wallet?.syncState()
        return true
    }

    /// Types asked for since `pruneEmptyAddressTypesAfterRestore` last began, as a merge does before it saves its reservations.
    private var ensuredAddressTypes: Set<AddressScriptType> = []

    func ensureMonitoring(_ addressType: AddressScriptType) {
        ensuredAddressTypes.insert(addressType)
        if !addressTypesToMonitor.contains(addressType) {
            var current = addressTypesToMonitor
            current.append(addressType)
            addressTypesToMonitor = current
        }
    }

    func ensureMonitoring(_ addressTypes: Set<AddressScriptType>) {
        addressTypes.forEach(ensureMonitoring)
    }

    typealias MonitorOnNode = @Sendable (AddressScriptType, _ isCurrent: @escaping @Sendable () -> Bool) async throws -> Void

    /// Has the running node watch types `ensureMonitoring` just added, until `isCurrent` says their wallet is gone. One that
    /// isn't running does from its next start.
    func monitorOnRunningNode(_ addressTypes: Set<AddressScriptType>, isCurrent: @escaping @Sendable () -> Bool, monitor: MonitorOnNode) async {
        for addressType in addressTypes {
            guard isCurrent() else { return }
            // Also for one the node still watches, as its removal may be queued: this waits behind it.
            do {
                try await monitor(addressType, isCurrent)
            } catch {
                guard isCurrent() else { return }
                guard !Self.nodeAlreadyInDesiredState(error, enabled: true) else { continue }
                Logger.warn("\(addressType) is monitored only from the node's next start: \(error)", context: "SettingsViewModel")
            }
        }
    }

    /// After a restore, watches every type with an address someone else holds, whatever the backed up settings say.
    func monitorReservedAddressTypes(reservations: ReceiveAddressReservationStore = .shared) async {
        await ensureMonitoring(reservations.reservedAddressTypes())
    }

    func monitorAllAddressTypes() {
        addressTypesToMonitor = AddressScriptType.allAddressTypes
    }

    private static let pendingRestoreAddressTypePruneKey = "pendingRestoreAddressTypePrune"

    /// Tracks whether to prune empty address types after restore (set when user taps Get Started; cleared when prune runs).
    var pendingRestoreAddressTypePrune: Bool {
        get { UserDefaults.standard.bool(forKey: Self.pendingRestoreAddressTypePruneKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.pendingRestoreAddressTypePruneKey) }
    }

    private static let pendingRestoreActivitySeenSinceKey = "pendingRestoreActivitySeenSince"

    /// When a seed restore began, or 0 when no restore is being suppressed.
    ///
    /// Set as the restore starts, before the node is started, so the replayed historical txs cannot
    /// slip a "Received" sheet through ahead of the flag. Doubles as the cutoff for the sweep that
    /// marks those txs seen, so a payment arriving mid-restore is not swept up with them. Cleared in
    /// AppViewModel's syncCompleted(.onchainWallet) handler once that sweep succeeds. #588
    var pendingRestoreActivitySeenSince: UInt64 {
        get { UInt64(UserDefaults.standard.double(forKey: Self.pendingRestoreActivitySeenSinceKey)) }
        set { UserDefaults.standard.set(Double(newValue), forKey: Self.pendingRestoreActivitySeenSinceKey) }
    }

    /// Whether replayed restore activity is still being suppressed.
    var pendingRestoreActivitySeen: Bool {
        pendingRestoreActivitySeenSince > 0
    }

    private static let restoreSyncedBlockHeightKey = "restoreSyncedBlockHeight"

    /// Chain tip of the first on-chain sync after the latest seed restore, or 0 when none completed.
    ///
    /// Everything confirmed at or below it was already on chain when the restore scanned the wallet, so
    /// it outlives the restore hold: a later rescan replays confirmations for those txs, and they must
    /// stay silent however long after the hold their events are handled. #588
    var restoreSyncedBlockHeight: UInt32 {
        get { UInt32(clamping: UserDefaults.standard.integer(forKey: Self.restoreSyncedBlockHeightKey)) }
        set { UserDefaults.standard.set(Int(newValue), forKey: Self.restoreSyncedBlockHeightKey) }
    }

    /// After restore, disables monitoring for address types with zero balance.
    /// Keeps nativeSegwit as primary and monitored; only types with funds, or with an address someone else holds, stay
    /// monitored.
    func pruneEmptyAddressTypesAfterRestore(
        reservations: ReceiveAddressReservationStore = .shared, balance: ((AddressScriptType) async throws -> UInt64)? = nil
    ) async {
        guard !isChangingAddressType else { return }

        ensuredAddressTypes = []
        var emptyTypes: Set<AddressScriptType> = []
        // Always keep nativeSegwit (primary, required for Lightning)
        let keptTypes = await reservations.reservedAddressTypes().union([.nativeSegwit])
        for type in addressTypesToMonitor where !keptTypes.contains(type) {
            do {
                let balance = if let balance {
                    try await balance(type)
                } else {
                    try await getBalanceForAddressType(type)
                }
                if balance == 0 {
                    emptyTypes.insert(type)
                }
            } catch {
                Logger.warn("Could not check balance for \(type), keeping monitored: \(error)")
                // Don't disable on error - fail safe
            }
        }

        // Another device's backup may have joined during the checks, so only the types found empty leave the list as it is now.
        let reservedTypes = await reservations.reservedAddressTypes()
        let toRemove = emptyTypes.intersection(addressTypesToMonitor).subtracting(reservedTypes).subtracting(ensuredAddressTypes)
        guard !toRemove.isEmpty || !isMonitoring(.nativeSegwit) else { return }

        addressTypesToMonitor.removeAll { toRemove.contains($0) }
        ensureMonitoring(.nativeSegwit)
        for type in toRemove where !isMonitoring(type) {
            do {
                try await lightningService.removeAddressTypeFromMonitor(type)
                Logger.debug("Pruned empty address type from monitoring: \(type)", context: "SettingsViewModel")
            } catch {
                Logger.error("Failed to remove address type \(type) from monitor: \(error)")
            }
        }
        if !toRemove.isEmpty {
            Task.detached { await PaykitWalletService.shared.syncPublicEndpoints() }
        }
        do {
            try await lightningService.sync()
            Logger.info(
                "Pruned empty address types after restore: \(addressTypesToMonitor.map(\.stringValue).joined(separator: ","))",
                context: "SettingsViewModel"
            )
        } catch {
            Logger.error("Failed to sync after prune: \(error)")
        }
    }

    /// Native SegWit monitoring is required to detect delayed Blocktank refund payments.
    func isRequiredRefundAddressType(_ addressType: AddressScriptType) -> Bool {
        addressType == .nativeSegwit
    }

    var selectedAddressType: AddressScriptType {
        get {
            LDKNode.AddressType.fromStorage(_selectedAddressType)
        }
        set {
            _selectedAddressType = newValue.stringValue
        }
    }

    /// - Parameter changeOnNode: Makes the type the node's primary one. Defaults to the running node.
    func updateAddressType(
        _ addressType: AddressScriptType, wallet: WalletViewModel? = nil, changeOnNode: (() async throws -> Void)? = nil
    ) async -> Bool {
        guard !isChangingAddressType else { return false }
        guard addressType != selectedAddressType else { return true }

        isChangingAddressType = true
        lastAddressTypeError = nil
        wallet?.setReceiveAddressTypeChanging(true)
        defer {
            wallet?.setReceiveAddressTypeChanging(false)
            isChangingAddressType = false
        }

        let previousSelectedAddressType = selectedAddressType
        let previousOnchainAddress = UserDefaults.standard.string(forKey: "onchainAddress") ?? ""
        let previousBip21 = UserDefaults.standard.string(forKey: "bip21") ?? ""

        selectedAddressType = addressType

        do {
            if let changeOnNode {
                try await changeOnNode()
            } else {
                try await lightningService.setPrimaryAddressType(addressType)
            }
        } catch {
            Logger.error("Failed to set primary address type: \(error)")
            lastAddressTypeError = error
            selectedAddressType = previousSelectedAddressType
            UserDefaults.standard.set(previousOnchainAddress, forKey: "onchainAddress")
            UserDefaults.standard.set(previousBip21, forKey: "bip21")
            if let wallet {
                wallet.onchainAddress = previousOnchainAddress
                wallet.bip21 = previousBip21
            }
            wallet?.syncState()
            return false
        }

        // The node goes on watching the type selected before. Only added to the list, which another device's backup may have
        // added to meanwhile.
        ensureMonitoring([addressType, previousSelectedAddressType, .nativeSegwit])
        // A type monitored only now may hold reserved addresses past its gap limit; revealed first, the sync sees them.
        await ReceiveAddressReservationStore.revealReservedForWallet()

        // The node's primary type is already changed, so a failed sync only delays balances.
        do {
            try await lightningService.sync()
        } catch {
            Logger.warn("Set primary address type to \(addressType) but sync failed: \(error)")
        }

        await generateAndUpdateAddress(addressType: addressType, wallet: wallet)

        wallet?.syncState()
        return true
    }

    private func generateAndUpdateAddress(addressType: AddressScriptType, wallet: WalletViewModel?) async {
        do {
            let newAddress = try await ReceiveAddressReservationStore.shared.nextNonReservedReceiveAddress(addressType: addressType) {
                try await LightningService.shared.newAddressInfoForType($0, isCurrent: $1)
            }
            guard addressType.matchesAddressFormat(newAddress, network: Env.network) else {
                Logger.error("Generated address did not match expected format for \(addressType.stringValue): \(newAddress)")
                return
            }
            UserDefaults.standard.set(newAddress, forKey: "onchainAddress")
            if let wallet {
                wallet.onchainAddress = newAddress
                wallet.bip21 = "bitcoin:\(newAddress)"
            }
        } catch {
            Logger.error("Failed to generate new address: \(error)")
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
        _coinSelectionAlgorithm = defaults.string(forKey: "coinSelectionAlgorithm") ?? CoinSelectionAlgorithm.branchAndBound.stringValue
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
        // The restored receive address may have been published as a Paykit endpoint, so Receive must not hand it out again.
        if let address = cache.onchainAddress, !address.isEmpty {
            var addresses = Set(defaults.stringArray(forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey) ?? [])
            addresses.insert(address)
            defaults.set(addresses.sorted(), forKey: ReceiveAddressReservationStore.legacyPublicAddressesKey)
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
