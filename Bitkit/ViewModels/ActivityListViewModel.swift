import BitkitCore
import Combine
import LDKNode
import SwiftUI

enum ActivityTab: CaseIterable, CustomStringConvertible {
    case all, sent, received, other

    var description: String {
        switch self {
        case .all:
            return t("wallet__activity_tabs__all")
        case .sent:
            return t("wallet__activity_tabs__sent")
        case .received:
            return t("wallet__activity_tabs__received")
        case .other:
            return t("wallet__activity_tabs__other")
        }
    }
}

@MainActor
class ActivityListViewModel: ObservableObject {
    @Published var filteredActivities: [Activity]? = nil
    @Published var lightningActivities: [Activity]? = nil
    @Published var onchainActivities: [Activity]? = nil
    @Published var searchText: String = ""
    @Published var startDate: Date?
    @Published var endDate: Date?
    @Published var selectedTags: Set<String> = []
    @Published var selectedTab: ActivityTab = .all

    /// Latest activities for home screen
    @Published var latestActivities: [Activity]? = nil

    /// Grouped activities for display
    @Published var groupedActivities: [ActivityGroupItem] = []

    private let coreService: CoreService
    private let lightningService: LightningService
    private let transferService: TransferService
    private let listPayments: () async -> [LDKNode.PaymentDetails]?
    private var searchCancellable: AnyCancellable?
    private var dateRangeCancellable: AnyCancellable?
    private var tagsCancellable: AnyCancellable?
    private var tabCancellable: AnyCancellable?
    private var activitiesChangedCancellable: AnyCancellable?

    @Published private(set) var availableTags: [String] = []

    var activitiesChangedPublisher: AnyPublisher<Void, Never> {
        coreService.activity.activitiesChangedPublisher
    }

    private func updateAvailableTags() async {
        do {
            availableTags = try await coreService.activity.allPossibleTags()
        } catch {
            Logger.error(error, context: "Failed to get available tags")
            availableTags = []
        }
    }

    init(
        coreService: CoreService = .shared,
        lightningService: LightningService = .shared,
        transferService: TransferService,
        listPayments: (() async -> [LDKNode.PaymentDetails]?)? = nil
    ) {
        self.coreService = coreService
        self.lightningService = lightningService
        self.transferService = transferService
        self.listPayments = listPayments ?? { await lightningService.listPayments() }

        // Setup search text subscription with debounce
        searchCancellable =
            $searchText
                .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in
                    Task { [weak self] in
                        await self?.updateFilteredActivities()
                    }
                }

        // Setup date range subscription
        dateRangeCancellable = Publishers.CombineLatest($startDate, $endDate)
            .sink { [weak self] _, _ in
                Task { [weak self] in
                    await self?.updateFilteredActivities()
                }
            }

        // Setup tags subscription
        tagsCancellable =
            $selectedTags
                .sink { [weak self] _ in
                    Task { [weak self] in
                        await self?.updateFilteredActivities()
                    }
                }

        // Setup tab subscription
        tabCancellable =
            $selectedTab
                .sink { [weak self] _ in
                    Task { [weak self] in
                        await self?.updateFilteredActivities()
                    }
                }

        activitiesChangedCancellable = coreService.activity.activitiesChangedPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { [weak self] in
                    await self?.syncState()
                }
            }

        Task {
            await syncState()
        }
    }

    /// Convenience initializer for testing and previews
    convenience init(
        coreService: CoreService = .shared,
        lightningService: LightningService = .shared
    ) {
        let transferService = TransferService(
            lightningService: lightningService
        )
        self.init(
            coreService: coreService,
            lightningService: lightningService,
            transferService: transferService
        )
    }

    func syncState() async {
        do {
            // Get latest activities first as that's displayed on the home view
            let limitLatest = UInt32(ActivityDisplayConstants.maxHomeActivityItems)
            // Fetch extra to account for potential filtering of replaced transactions.
            // walletId nil → global: merges the Bitkit wallet with watch-only hardware wallets.
            let latest = try await coreService.activity.get(filter: .all, limit: limitLatest * 3, walletId: nil)
            let filtered = await filterOutReplacedSentTransactions(latest)
            latestActivities = Array(filtered.prefix(Int(limitLatest)))

            // Fetch all activities
            await updateFilteredActivities()

            lightningActivities = try await coreService.activity.get(filter: .lightning)

            let onchain = try await coreService.activity.get(filter: .onchain)
            onchainActivities = await filterOutReplacedSentTransactions(onchain)

            // Update available tags
            await updateAvailableTags()
        } catch {
            Logger.error(error, context: "Failed to sync activities")
        }
    }

    func clearDateRange() {
        startDate = nil
        endDate = nil
    }

    func clearTags() {
        selectedTags.removeAll()
    }

    func resetFilters() {
        searchText = ""
        startDate = nil
        endDate = nil
        selectedTags.removeAll()
        selectedTab = .all
    }

    private func updateFilteredActivities() async {
        do {
            // Convert dates to timestamps if they exist, ensuring start date is start of day and end date is end of day
            let minDate = startDate.map {
                let startOfDay = Calendar.current.startOfDay(for: $0)
                return UInt64(startOfDay.timeIntervalSince1970)
            }

            let maxDate = endDate.map {
                let nextDay = Calendar.current.startOfDay(for: Calendar.current.date(byAdding: .day, value: 1, to: $0) ?? $0)
                return UInt64(nextDay.timeIntervalSince1970 - 1)
            }

            // Apply base filtering. walletId nil → global so the All Activity list merges the
            // Bitkit wallet with watch-only hardware wallets.
            let baseFilteredActivities = try await coreService.activity.get(
                filter: .all,
                tags: selectedTags.isEmpty ? nil : Array(selectedTags),
                search: searchText.isEmpty ? nil : searchText,
                minDate: minDate,
                maxDate: maxDate,
                walletId: nil
            )

            // Filter out replaced sent transactions that appear in another transaction's boostTxIds.
            let filteredOutReplaced = await filterOutReplacedSentTransactions(baseFilteredActivities)

            // Apply tab filtering
            filteredActivities = filterActivitiesByTab(filteredOutReplaced, selectedTab: selectedTab)

            // Update grouped activities
            updateGroupedActivities()
        } catch {
            Logger.error(error, context: "Failed to filter activities")
        }
    }

    private var isSyncingLdkNodePayments: Bool = false
    func syncLdkNodePayments() async throws {
        guard !isSyncingLdkNodePayments else {
            Logger.warn("LDK node payments are already being synced, skipping")
            return
        }

        isSyncingLdkNodePayments = true
        defer { isSyncingLdkNodePayments = false }

        try await coreService.activity.withPaymentSync { @MainActor [self] in
            guard let ldkPayments = await listPayments() else { return }
            try await coreService.activity.syncLdkNodePayments(ldkPayments)
            await syncState()

            // This ensures pending transfers are marked as settled when channels become ready
            do {
                try await transferService.syncTransferStates()
                Logger.debug("Transfer states synced after LDK payments sync", context: "ActivityListViewModel")
            } catch {
                Logger.error("Failed to sync transfer states after LDK payments sync", context: error.localizedDescription)
                // Don't throw - we don't want to fail the entire sync if transfer sync fails
            }
        }
    }

    // MARK: - Tag Methods

    func getActivities(withTag tag: String) async throws -> [Activity] {
        try await coreService.activity.get(tags: [tag])
    }

    /// Find activity by payment hash or transaction ID
    func findActivity(
        byPaymentId paymentId: String,
        walletId: String = WalletScope.default
    ) async throws -> Activity {
        guard !paymentId.isEmpty else {
            throw AppError(message: "Payment ID is empty", debugMessage: nil)
        }

        let activities = try await coreService.activity.get(filter: .all, limit: 50, walletId: walletId)
        let activity = activities.first { activity in
            switch activity {
            case let .lightning(ln):
                return ln.id == paymentId
            case let .onchain(on):
                return on.txId == paymentId
            }
        }

        guard let activity else {
            throw AppError(
                message: "Activity not found",
                debugMessage: "Could not find activity for payment ID: \(paymentId)"
            )
        }

        return activity
    }

    func contactActivities(publicKey: String) async throws -> [Activity] {
        try await coreService.activity.get(contact: publicKey, sortDirection: .desc)
    }

    func setContact(
        _ contactPublicKey: String?,
        forPaymentId paymentId: String,
        walletId: String = WalletScope.default,
        syncLdkPayments: Bool = true
    ) async throws {
        if syncLdkPayments {
            try? await syncLdkNodePayments()
        }

        try await coreService.activity.setContact(contactPublicKey, forActivity: paymentId, walletId: walletId)
        await syncState()
    }

    func getAllPossibleTags() async throws -> [String] {
        try await coreService.activity.allPossibleTags()
    }

    func appendTags(toActivity activityId: String, tags: [String], walletId: String = WalletScope.default) async throws {
        try await coreService.activity.appendTags(toActivity: activityId, tags, walletId: walletId)
        // Refresh the activities after adding a tag
        await syncState()
    }

    func removeTag(fromActivity activityId: String, tag: String) async throws {
        try await coreService.activity.dropTags(fromActivity: activityId, [tag])
        // Refresh the activities after removing a tag
        await syncState()
    }

    func getTagsForActivity(_ activityId: String) async throws -> [String] {
        try await coreService.activity.tags(forActivity: activityId)
    }

    // MARK: - Boost Methods

    static func boost(
        activityId: String, feeRate: UInt32, wallet: any OnchainBackend, activities: ActivityService,
        attempts: OnchainSendAttemptService = .shared, handOn: @escaping OnchainHandOn = OnchainPaymentFollowers.handOn
    ) async throws -> OnchainSendOutcome {
        let sent = OnchainBoostOutcome()
        var address = ""
        if case let .onchain(activity)? = try await activities.getActivity(id: activityId) {
            address = activity.address
        }
        do {
            try await activities.boostOnchainTransaction(activityId: activityId) { [address] txid, isCpfp in
                // A transaction of the payment that has no outcome yet is raised from Send Pending only.
                guard await !attempts.isCandidateOfOpenAttempt(txid: txid) else { throw OnchainSendAttemptError.unresolved }
                let outcome = if isCpfp {
                    try await wallet.accelerateByCpfp(txid: txid, satsPerVByte: UInt64(feeRate), destination: nil)
                } else {
                    try await wallet.bumpFeeByRbf(txid: txid, satsPerVByte: UInt64(feeRate)) { replacement in
                        try await handOn(OnchainReplacement(
                            txid: replacement.lowercased(), earlierTxids: [txid], address: address,
                            walletIndex: LightningService.shared.currentWalletIndex, mayFundSpending: true
                        ))
                    }
                }
                let txidToRecord = try Self.boostToRecord(outcome, isCpfp: isCpfp)
                sent.set(outcome)
                return txidToRecord
            }
        } catch {
            // Once the boost is out, a record that fails does not make it a failed one
            guard sent.value != nil else { throw error }
            Logger.error("Failed to record the boost of activity \(activityId): \(error)", context: "ActivityListViewModel.boost")
        }
        guard let outcome = sent.value else { throw OnchainSendAttemptError.unresolved }
        return outcome
    }

    /// The txid the app records on the boosted activity itself. Nil leaves the activities to the wallet's events: for
    /// a boost that may be out, and for a replacement, which they link. A refused boost throws.
    nonisolated static func boostToRecord(_ outcome: OnchainSendOutcome, isCpfp: Bool) throws -> String? {
        switch outcome {
        case let .accepted(txid): isCpfp ? txid : nil
        case .unknown: nil
        case let .rejected(_, reason):
            throw AppError(message: "wallet__boost_error_msg", debugMessage: "The boost was refused: \(reason)")
        }
    }

    /// Boosts the activity's transaction. `accepted`: the boost is out and recorded. `unknown`: it may be out; the
    /// wallet's events show it when it arrives. A boost that was not sent throws.
    func boost(activityId: String, feeRate: UInt32) async throws -> OnchainSendOutcome {
        do {
            let outcome = try await Self.boost(
                activityId: activityId, feeRate: feeRate, wallet: OnchainWallets.sending, activities: coreService.activity
            )
            // Refresh the activities after boosting
            await syncState()
            return outcome
        } catch {
            Logger.error(error, context: "Failed to boost activity \(activityId)")
            throw error
        }
    }
}

// MARK: - Activity Grouping

enum ActivityGroupItem: Hashable {
    case header(String)
    case activity(Activity)
}

extension ActivityListViewModel {
    func groupActivities(_ activities: [Activity]) -> [ActivityGroupItem] {
        let calendar = Calendar.current
        let now = Date()

        // Calculate date boundaries
        let beginningOfDay = calendar.startOfDay(for: now)
        let beginningOfYesterday = calendar.date(byAdding: .day, value: -1, to: beginningOfDay)!
        let beginningOfWeek = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        let beginningOfMonth = calendar.dateInterval(of: .month, for: now)?.start ?? now
        let beginningOfYear = calendar.dateInterval(of: .year, for: now)?.start ?? now

        // Group activities
        var today: [Activity] = []
        var yesterday: [Activity] = []
        var thisWeek: [Activity] = []
        var thisMonth: [Activity] = []
        var thisYear: [Activity] = []
        var earlier: [Activity] = []

        for activity in activities {
            let timestamp: UInt64 = switch activity {
            case let .lightning(ln):
                ln.timestamp
            case let .onchain(on):
                on.timestamp
            }

            let activityDate = Date(timeIntervalSince1970: TimeInterval(timestamp))

            if activityDate >= beginningOfDay {
                today.append(activity)
            } else if activityDate >= beginningOfYesterday {
                yesterday.append(activity)
            } else if activityDate >= beginningOfWeek {
                thisWeek.append(activity)
            } else if activityDate >= beginningOfMonth {
                thisMonth.append(activity)
            } else if activityDate >= beginningOfYear {
                thisYear.append(activity)
            } else {
                earlier.append(activity)
            }
        }

        // Build result array using localized headers
        var result: [ActivityGroupItem] = []

        if !today.isEmpty {
            let headerDate =
                today.first.map { activity in
                    let timestamp: UInt64 = switch activity {
                    case let .lightning(ln): ln.timestamp
                    case let .onchain(on): on.timestamp
                    }
                    return Date(timeIntervalSince1970: TimeInterval(timestamp))
                } ?? now
            result.append(.header(DateFormatterHelpers.getActivityGroupHeader(for: headerDate)))
            result.append(contentsOf: today.map { .activity($0) })
        }

        if !yesterday.isEmpty {
            let headerDate =
                yesterday.first.map { activity in
                    let timestamp: UInt64 = switch activity {
                    case let .lightning(ln): ln.timestamp
                    case let .onchain(on): on.timestamp
                    }
                    return Date(timeIntervalSince1970: TimeInterval(timestamp))
                } ?? beginningOfYesterday
            result.append(.header(DateFormatterHelpers.getActivityGroupHeader(for: headerDate)))
            result.append(contentsOf: yesterday.map { .activity($0) })
        }

        if !thisWeek.isEmpty {
            let headerDate =
                thisWeek.first.map { activity in
                    let timestamp: UInt64 = switch activity {
                    case let .lightning(ln): ln.timestamp
                    case let .onchain(on): on.timestamp
                    }
                    return Date(timeIntervalSince1970: TimeInterval(timestamp))
                } ?? beginningOfWeek
            result.append(.header(DateFormatterHelpers.getActivityGroupHeader(for: headerDate)))
            result.append(contentsOf: thisWeek.map { .activity($0) })
        }

        if !thisMonth.isEmpty {
            let headerDate =
                thisMonth.first.map { activity in
                    let timestamp: UInt64 = switch activity {
                    case let .lightning(ln): ln.timestamp
                    case let .onchain(on): on.timestamp
                    }
                    return Date(timeIntervalSince1970: TimeInterval(timestamp))
                } ?? beginningOfMonth
            result.append(.header(DateFormatterHelpers.getActivityGroupHeader(for: headerDate)))
            result.append(contentsOf: thisMonth.map { .activity($0) })
        }

        if !thisYear.isEmpty {
            let headerDate =
                thisYear.first.map { activity in
                    let timestamp: UInt64 = switch activity {
                    case let .lightning(ln): ln.timestamp
                    case let .onchain(on): on.timestamp
                    }
                    return Date(timeIntervalSince1970: TimeInterval(timestamp))
                } ?? beginningOfYear
            result.append(.header(DateFormatterHelpers.getActivityGroupHeader(for: headerDate)))
            result.append(contentsOf: thisYear.map { .activity($0) })
        }

        if !earlier.isEmpty {
            let headerDate =
                earlier.first.map { activity in
                    let timestamp: UInt64 = switch activity {
                    case let .lightning(ln): ln.timestamp
                    case let .onchain(on): on.timestamp
                    }
                    return Date(timeIntervalSince1970: TimeInterval(timestamp))
                } ?? Date.distantPast
            result.append(.header(DateFormatterHelpers.getActivityGroupHeader(for: headerDate)))
            result.append(contentsOf: earlier.map { .activity($0) })
        }

        return result
    }

    private func updateGroupedActivities() {
        if let activities = filteredActivities {
            groupedActivities = groupActivities(activities)
        } else {
            groupedActivities = []
        }
    }

    /// Filter out replaced sent transactions that appear in another transaction's boostTxIds
    private func filterOutReplacedSentTransactions(_ activities: [Activity]) async -> [Activity] {
        // Boost chains never cross wallets, so each wallet is checked against its own cached set.
        var txIdsInBoostTxIdsByWallet: [String: Set<String>] = [:]
        for walletId in Set(activities.map(\.walletId)) {
            txIdsInBoostTxIdsByWallet[walletId] = await coreService.activity.getTxIdsInBoostTxIds(walletId: walletId)
        }

        return activities.filter {
            !$0.isReplacedSentTransaction(txIdsInBoostTxIds: txIdsInBoostTxIdsByWallet[$0.walletId] ?? [])
        }
    }

    /// Filter activities based on the selected tab
    private func filterActivitiesByTab(_ activities: [Activity], selectedTab: ActivityTab) -> [Activity] {
        switch selectedTab {
        case .all:
            return activities
        case .sent:
            return activities.filter { activity in
                switch activity {
                case let .lightning(ln):
                    return ln.txType == .sent
                case let .onchain(on):
                    return on.txType == .sent && !on.isTransfer
                }
            }
        case .received:
            return activities.filter { activity in
                switch activity {
                case let .lightning(ln):
                    return ln.txType == .received
                case let .onchain(on):
                    return on.txType == .received && !on.isTransfer
                }
            }
        case .other:
            return activities.filter { activity in
                switch activity {
                case .lightning:
                    return false // Lightning activities are never transfers
                case let .onchain(on):
                    return on.isTransfer
                }
            }
        }
    }
}

/// The outcome of the one broadcast a boost makes, handed out of the activity service's work.
private final class OnchainBoostOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: OnchainSendOutcome?

    var value: OnchainSendOutcome? {
        lock.withLock { outcome }
    }

    func set(_ outcome: OnchainSendOutcome) {
        lock.withLock { self.outcome = outcome }
    }
}
