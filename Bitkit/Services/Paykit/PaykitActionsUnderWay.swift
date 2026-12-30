import Combine
import Foundation
import Paykit

/// The answers and changes to subscriptions and Allowances that aren't over yet. They belong to the app and not to the sheet each was
/// made in, which can be closed and opened again meanwhile: Paykit's call takes 40 seconds and more while its server doesn't answer.
@Observable @MainActor
final class PaykitActionsUnderWay {
    static let shared = PaykitActionsUnderWay { PaykitWalletService.readFeedNow() }

    enum Action {
        case propose, accept, decline, end
    }

    /// What an action is about. There is one at a time for each, so accepting and declining exclude each other too.
    enum Subject: Hashable {
        case subscription(PaykitSubscription.ID)
        /// By its record.
        case allowance(Data)
        /// The contact a new Allowance is for, which has no record yet.
        case contact(String)
    }

    private struct UnderWay {
        let id = UUID()
        let action: Action
        /// When its call went through. From then on it only waits for the list to show it.
        var sentAt: ContinuousClock.Instant?
        /// The Allowance it set, if any.
        var record: Data?
        /// Whether the user is to be told when it isn't confirmed in time: once, and not after Paykit answered.
        var tellsUnconfirmed = true
        /// How many steps of its call are done: the time it may take to answer counts from the last one.
        var finishedSteps = 0
        var steppedAt: ContinuousClock.Instant?
        /// Whether Paykit confirmed it while its call was still reading what came of it.
        var isConfirmed = false
        /// Whether something that Paykit had kept was refused since this began.
        var mayBeRefused = false
    }

    /// Tells of an action that went through, with the record of a new Allowance, so that a sheet about the same closes: as its call did,
    /// and as it is over, for a sheet opened in between.
    let wentThrough = PassthroughSubject<(action: Action, subject: Subject, record: Data?), Never>()

    /// Tells of the Allowance a contact had already, so that the sheet for a new one shows it instead.
    let foundEarlier = PassthroughSubject<(contact: String, allowance: PaykitAllowance), Never>()

    /// The action whose call is running, so that a call left over from before a `reset` moves no later one.
    @TaskLocal private static var calling: UUID?

    private var underWay: [Subject: UnderWay] = [:]
    /// Has the feed read without waiting for something new.
    private let readFeed: () -> Void

    init(readFeed: @escaping () -> Void = {}) {
        self.readFeed = readFeed
    }

    /// What is under way for `subject`, whose button shows it.
    func action(on subject: Subject) -> Action? {
        underWay[subject]?.action
    }

    /// Makes `call`, once the user confirmed it with Face ID or the PIN, unless an action on the same subject is under way. One that
    /// failed is over at once and can be made again. One that went through is over when `isListed` says that the list shows it, and
    /// else once the feed was read to its end: Paykit may have kept it. One that isn't `busyUntilRead` can be made again before that.
    /// `record` is for `wentThrough`. Nobody hears why one failed that a sign-out ended before. An end that may have been refused while
    /// the call ran throws `CancellationError`: its sheet stays, and only an error frees its swipe for another try.
    func run<T>(
        _ action: Action, on subject: Subject, busyUntilRead: Bool = true, _ call: () async throws -> T,
        record: (T) -> Data? = { _ in nil }, isListed: (T) async -> Bool = { _ in true }
    ) async throws -> T {
        guard underWay[subject] == nil else { throw CancellationError() }
        let started = UnderWay(action: action)
        underWay[subject] = started
        let answer: T
        do {
            answer = try await Self.$calling.withValue(started.id) { try await call() }
        } catch {
            throw end(started, on: subject) ? error : CancellationError()
        }
        guard var sent = underWay[subject], sent.id == started.id else { return answer }
        sent.sentAt = .now
        sent.record = record(answer)
        underWay[subject] = sent
        tell(sent, on: subject)
        let isListed = await isListed(answer)
        // The read that the call had asked for can have begun before `sentAt`, and the next one comes up to a minute later.
        if !isListed, underWay[subject]?.id == started.id {
            readFeed()
        }
        if isListed || !busyUntilRead {
            endSent(started, on: subject)
        }
        guard action != .end || !sent.mayBeRefused else { throw CancellationError() }
        return answer
    }

    /// Whether to tell the user that what is under way for `subject` isn't confirmed yet: once, and not after its call went through.
    func tellsUnconfirmed(_ subject: Subject) -> Bool {
        guard let started = underWay[subject], started.sentAt == nil, started.tellsUnconfirmed else { return false }
        underWay[subject]?.tellsUnconfirmed = false
        return true
    }

    /// The call of the acceptance under way for `subject` got one step further. From any other call it counts nothing.
    func finishedStep(on subject: Subject) {
        guard let acceptance = underWay[subject], acceptance.action == .accept, acceptance.id == Self.calling else { return }
        underWay[subject]?.finishedSteps += 1
        underWay[subject]?.steppedAt = .now
    }

    /// As `finishedStep(on:)`, for a step of a call that doesn't know what it is about.
    func finishedStepOfCall() {
        guard let subject = underWay.first(where: { $0.value.id == Self.calling })?.key else { return }
        finishedStep(on: subject)
    }

    func finishedSteps(on subject: Subject) -> Int {
        underWay[subject]?.finishedSteps ?? 0
    }

    /// When its last step finished.
    func steppedAt(on subject: Subject) -> ContinuousClock.Instant? {
        underWay[subject]?.steppedAt
    }

    /// Paykit confirmed what is under way for `subject`, whose call still reads what came of it.
    func wasConfirmed(_ subject: Subject) {
        guard underWay[subject]?.id == Self.calling else { return }
        underWay[subject]?.tellsUnconfirmed = false
        underWay[subject]?.isConfirmed = true
        finishedStep(on: subject)
    }

    func isConfirmed(_ subject: Subject) -> Bool {
        underWay[subject]?.isConfirmed ?? false
    }

    /// The feed was read to its end by a read that began at `start`, which sent what Paykit had kept until then.
    func feedWasRead(since start: ContinuousClock.Instant) {
        for (subject, sent) in underWay {
            guard let sentAt = sent.sentAt, sentAt <= start else { continue }
            endSent(sent, on: subject)
        }
    }

    /// Ends one whose call went through and tells of it.
    private func endSent(_ started: UnderWay, on subject: Subject) {
        guard let sent = underWay[subject], end(started, on: subject) else { return }
        tell(sent, on: subject)
    }

    /// What may have been refused instead tells nobody that it went through, so a sheet about it stays, and the lists say how it ended.
    /// The one for a new Allowance closes all the same: left open, it could send a second one beside the first.
    private func tell(_ sent: UnderWay, on subject: Subject) {
        guard !sent.mayBeRefused || sent.action == .propose else { return }
        wentThrough.send((sent.action, subject, sent.record))
    }

    /// The server refused for good something that Paykit had kept, which can be any of what is under way.
    func keptWasRefused() {
        for subject in underWay.keys {
            underWay[subject]?.mayBeRefused = true
        }
    }

    /// The identity they were for signed out, or its Paykit store was deleted.
    func reset() {
        underWay = [:]
    }

    /// Returns whether it was still under way.
    @discardableResult
    private func end(_ ended: UnderWay, on subject: Subject) -> Bool {
        guard underWay[subject]?.id == ended.id else { return false }
        underWay[subject] = nil
        return true
    }
}
