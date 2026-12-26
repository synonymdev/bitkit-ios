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
        /// Whether something that Paykit had kept was refused since this began.
        var mayBeRefused = false
    }

    /// Tells of an action that went through, so that a sheet about the same closes: as its call did, and as it is over, for a sheet
    /// opened in between.
    let wentThrough = PassthroughSubject<(action: Action, subject: Subject), Never>()

    /// Tells of the Allowance a contact had already, so that the sheet for a new one shows it instead.
    let foundEarlier = PassthroughSubject<(contact: String, allowance: PaykitAllowance), Never>()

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
    /// else once the feed was read to its end: Paykit may have kept it. Nobody hears why one failed that a sign-out ended before.
    func run<T>(
        _ action: Action, on subject: Subject, _ call: () async throws -> T, isListed: (T) async -> Bool = { _ in true }
    ) async throws -> T {
        guard underWay[subject] == nil else { throw CancellationError() }
        let started = UnderWay(action: action)
        underWay[subject] = started
        let answer: T
        do {
            answer = try await call()
        } catch {
            throw end(started, on: subject) ? error : CancellationError()
        }
        guard underWay[subject]?.id == started.id else { return answer }
        underWay[subject]?.sentAt = .now
        wentThrough.send((action, subject))
        guard await isListed(answer) else {
            // The read that the call had asked for can have begun before `sentAt`, and the next one comes up to a minute later.
            if underWay[subject]?.id == started.id {
                readFeed()
            }
            return answer
        }
        if end(started, on: subject) {
            wentThrough.send((action, subject))
        }
        return answer
    }

    /// The feed was read to its end by a read that began at `start`, which sent what Paykit had kept until then. What may have been
    /// refused instead tells nobody that it went through, so a sheet about it stays, and the lists say how it ended. The one for a new
    /// Allowance closes all the same: left open, it could send a second one beside the first.
    func feedWasRead(since start: ContinuousClock.Instant) {
        for (subject, sent) in underWay {
            guard let sentAt = sent.sentAt, sentAt <= start else { continue }
            end(sent, on: subject)
            if !sent.mayBeRefused || sent.action == .propose {
                wentThrough.send((sent.action, subject))
            }
        }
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
