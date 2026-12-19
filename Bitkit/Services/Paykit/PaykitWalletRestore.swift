import Foundation
import Observation
import Paykit

/// The wallet calls a restored wallet's questions need (Paykit host guide, "Restoring a backup").
protocol PaykitRestoreWallet: Sendable {
    func restoreState() async throws -> WalletRestoreState
    func reconcile() async throws -> WalletReconciliation
    func confirmRestoredRegistrations(registrations: [UInt64]) async throws
    func refuseRestoredRegistrations(registrations: [UInt64]) async throws
    func endConfirmedReconciliation() async throws
    func heldLists() async throws -> [HeldList]
    func confirmHeldList(held: HeldList) async throws
}

extension NativeWallet: PaykitRestoreWallet {}

/// What a restored Paykit wallet asks the user, one question at a time on the contacts list: who has the device the
/// backup came from, a backup the Dispatch can't verify, registrations made since the backup, the reconciliation report,
/// lists held over missing history and a conflict between two of this app's records.
@MainActor
@Observable
final class PaykitWalletRestore {
    static let shared = PaykitWalletRestore()

    enum Question: Equatable {
        case device
        case namingKey
        case registrations([UInt64])
        case reconciled(hasDoubtful: Bool, isPayerSkipped: Bool)
        case held(HeldList)
        case ownRecordConflict
    }

    private struct Answer {
        let device: BackupDevice
        let attempt: PaykitOpenAttempt
    }

    /// A restored backup waits to install its wallet until the user says who has the device it came from.
    private(set) var isDeviceNeeded = false
    /// The Dispatch couldn't authenticate the backup's naming key: restoring needs a backup with a signed part, or this
    /// device sets payments up as new.
    private(set) var isNamingKeyRefused = false
    private(set) var registrations: [UInt64] = []
    private(set) var reconciliation: WalletReconciliation?
    private(set) var heldLists: [HeldList] = []
    /// Two records of this app share one update time, so the earlier one stays until a later one ends it.
    private(set) var hasOwnRecordConflict = false
    private var isNamingKeyDismissed = false
    /// The device question put off by Later or a failed answer, asked again on the next visit.
    private var isDeviceDismissed = false
    /// Counts Later on the naming key question, so a start asks it again only when no Later came since it began.
    @ObservationIgnored private(set) var namingKeyDismissals = 0
    /// Held lists put off by message ID, asked again on the next visit.
    private var dismissedLists: Set<String> = []
    /// The registrations or reconciliation question whose answer failed, asked again on the next visit.
    private var isAnswerPutOff = false
    @ObservationIgnored private var answer: Answer?
    /// The last device answer was "Set Up as New" on the naming key question, which an open that fails asks again.
    @ObservationIgnored private var isNamingKeyAnswered = false
    /// Own record conflicts already raised, by event ID, so one the feed can't acknowledge yet isn't asked again.
    @ObservationIgnored private var raisedConflicts: Set<Data> = []
    /// Counts the resets, so a call that began before a sign-out or wipe writes nothing after it.
    @ObservationIgnored private(set) var generation = 0
    /// Counts the answers, so a read that began before one doesn't bring back what it answered.
    @ObservationIgnored private var answers = 0
    @ObservationIgnored private var isReconciling = false
    /// An answer runs: no question shows until it ends, even on a contacts list opened anew meanwhile.
    private(set) var isAnswering = false

    /// The question to show now, in the order the restore needs the answers.
    var question: Question? {
        if isDeviceNeeded {
            return isDeviceDismissed ? nil : .device
        }
        if isNamingKeyRefused, !isNamingKeyDismissed {
            return .namingKey
        }
        if !registrations.isEmpty {
            return isAnswerPutOff ? nil : .registrations(registrations)
        }
        if let reconciliation {
            guard !isAnswerPutOff else { return nil }
            return .reconciled(hasDoubtful: !reconciliation.doubtful.isEmpty, isPayerSkipped: reconciliation.payerSkipped)
        }
        if let held = heldLists.first(where: { !dismissedLists.contains($0.msgId) }) {
            return .held(held)
        }
        return hasOwnRecordConflict ? .ownRecordConflict : nil
    }

    /// Marks an answer as running; false while another one runs.
    func beginAnswering() -> Bool {
        guard !isAnswering else { return false }
        isAnswering = true
        return true
    }

    func endAnswering() {
        isAnswering = false
    }

    /// A start found a restore waiting. A naming key Dispatch refused stays the question, as the device answer can't
    /// open the wallet until it is confirmed, and the start asks it again if Later put it off before the start began
    /// (`dismissalsAtStart`), as a takeover's start does; a Later given while it ran answers this start too.
    func askDevice(unlessDismissedSince dismissalsAtStart: Int? = nil) {
        guard !isNamingKeyRefused else {
            if dismissalsAtStart.map({ $0 == namingKeyDismissals }) ?? true {
                isNamingKeyDismissed = false
            }
            return
        }
        isDeviceNeeded = true
    }

    /// The start the device answer was for didn't open the wallet: the question it answered comes back, unless a sign-out
    /// or wipe came since or the start raised another one, such as the naming key's.
    func askDeviceAgain(generation: Int) {
        guard generation == self.generation, !isNamingKeyRefused else { return }
        if isNamingKeyAnswered {
            refuseNamingKey()
        } else {
            isDeviceNeeded = true
        }
    }

    /// The answer holds only within `attempt`, so a shutdown or wipe before its start restores nothing. Returns whether
    /// the device or naming key question was still open.
    func answer(_ device: BackupDevice, attempt: PaykitOpenAttempt, generation: Int) -> Bool {
        guard generation == self.generation, isDeviceNeeded || isNamingKeyRefused else { return false }
        // The device question comes first, so with both open the answer was the device's.
        isNamingKeyAnswered = !isDeviceNeeded
        isDeviceNeeded = false
        isNamingKeyRefused = false
        isNamingKeyDismissed = false
        answer = Answer(device: device, attempt: attempt)
        return true
    }

    /// Clears an answer the start it was given for did not use.
    func dropAnswer(for attempt: PaykitOpenAttempt) {
        if answer?.attempt === attempt {
            answer = nil
        }
    }

    /// The answer given for this attempt, cleared so it restores at most once.
    func takeDevice(attempt: PaykitOpenAttempt) -> BackupDevice? {
        defer { answer = nil }
        guard let answer, answer.attempt === attempt, attempt.isCurrent else { return nil }
        return answer.device
    }

    func refuseNamingKey() {
        isNamingKeyRefused = true
        isNamingKeyDismissed = false
    }

    /// A visit to the contacts list asks again what Later put off.
    func clearDismissals() {
        isDeviceDismissed = false
        isNamingKeyDismissed = false
        dismissedLists = []
        isAnswerPutOff = false
    }

    /// An answer that failed, offline or refused by the Dispatch: its question waits for the next visit. A held list's
    /// already has Later.
    func putOff(_ question: Question) {
        switch question {
        case .registrations, .reconciled: isAnswerPutOff = true
        case let .held(list): dismissedLists.insert(list.msgId)
        case .device: isDeviceDismissed = true
        case .namingKey: isNamingKeyDismissed = true
        default: break
        }
    }

    func dismissDevice() {
        isDeviceDismissed = true
    }

    func dismissNamingKey() {
        isNamingKeyDismissed = true
        namingKeyDismissals += 1
    }

    func dismissHeldList(_ held: HeldList) {
        dismissedLists.insert(held.msgId)
    }

    /// Raises the conflicts among `eventIds` not raised before.
    func raiseOwnRecordConflict(_ eventIds: [Data]) {
        guard !raisedConflicts.isSuperset(of: eventIds) else { return }
        raisedConflicts.formUnion(eventIds)
        hasOwnRecordConflict = true
    }

    func dismissOwnRecordConflict() {
        hasOwnRecordConflict = false
    }

    /// A stop or an identity change: nothing is left to ask.
    func reset() {
        isDeviceNeeded = false
        isDeviceDismissed = false
        isNamingKeyRefused = false
        isNamingKeyDismissed = false
        registrations = []
        reconciliation = nil
        heldLists = []
        hasOwnRecordConflict = false
        dismissedLists = []
        isAnswerPutOff = false
        answer = nil
        isNamingKeyAnswered = false
        raisedConflicts = []
        generation += 1
        isReconciling = false
    }

    /// After each read: the held lists, then the open registrations question, then the reconciliation report once its
    /// resolved outcomes are handled.
    func afterReceive(_ wallet: PaykitRestoreWallet, handle: @Sendable ([PaymentOutcome]) async throws -> Void) async throws {
        let started = generation
        let answered = answers
        let held = try await wallet.heldLists()
        let state = try await wallet.restoreState()
        guard started == generation, answered == answers else { return }
        heldLists = held
        registrations = state.registrations
        // One reconciliation at a time, so the feed and an answer never both run it or bring back an ended report.
        guard state.reconciling, state.registrations.isEmpty, reconciliation == nil, !isReconciling else { return }
        isReconciling = true
        defer {
            if started == generation {
                isReconciling = false
            }
        }
        let report = try await wallet.reconcile()
        guard started == generation else { return }
        Logger.info(
            "Reconciled restored Paykit wallet, resolved=\(report.resolved.count) doubtful=\(report.doubtful.count)",
            context: "PaykitWalletRestore"
        )
        try await handle(report.resolved)
        guard started == generation else { return }
        reconciliation = report
    }

    /// The user recognizes every registration shown as the old device's own; the reconciliation follows.
    func confirmRegistrations(
        _ shown: [UInt64],
        wallet: PaykitRestoreWallet,
        handle: @Sendable ([PaymentOutcome]) async throws -> Void
    ) async throws {
        let started = generation
        try await wallet.confirmRestoredRegistrations(registrations: shown)
        guard answered(since: started) else { return }
        registrations = []
        await refreshAfterAnswer { try await self.afterReceive(wallet, handle: handle) }
    }

    /// The user can't account for the registrations shown: the Dispatch stops this app and asks for revocation.
    func refuseRegistrations(
        _ shown: [UInt64],
        wallet: PaykitRestoreWallet,
        handle: @Sendable ([PaymentOutcome]) async throws -> Void
    ) async throws {
        let started = generation
        try await wallet.refuseRestoredRegistrations(registrations: shown)
        guard answered(since: started) else { return }
        registrations = []
        await refreshAfterAnswer { try await self.afterReceive(wallet, handle: handle) }
    }

    /// The user has seen the report: the restore's reconciliation ends.
    func endReconciliation(wallet: PaykitRestoreWallet) async throws {
        let started = generation
        try await wallet.endConfirmedReconciliation()
        guard answered(since: started) else { return }
        reconciliation = nil
    }

    /// Only after the user saw that an earlier list from this payee may be used up or withdrawn.
    func confirmHeldList(_ held: HeldList, wallet: PaykitRestoreWallet) async throws {
        let started = generation
        try await wallet.confirmHeldList(held: held)
        guard answered(since: started) else { return }
        heldLists.removeAll { $0.msgId == held.msgId }
        let answered = answers
        await refreshAfterAnswer {
            let lists = try await wallet.heldLists()
            // Another answer or a reset meanwhile makes this read stale, as in `afterReceive`.
            guard started == self.generation, answered == self.answers else { return }
            self.heldLists = lists
        }
    }

    /// The read after an answer the wallet took. Its failure is no failure of the answer: the next receive reads again.
    private func refreshAfterAnswer(_ read: () async throws -> Void) async {
        do {
            try await read()
        } catch {
            Logger.warn("Paykit restore not read after an answer: \(PaykitWalletService.describe(error))", context: "PaykitWalletRestore")
        }
    }

    /// An answer the wallet took: reads begun before it are stale, and the backup takes the change. False after a reset.
    private func answered(since started: Int) -> Bool {
        guard started == generation else { return false }
        answers += 1
        PaykitWalletService.markBackupChanged()
        return true
    }
}
