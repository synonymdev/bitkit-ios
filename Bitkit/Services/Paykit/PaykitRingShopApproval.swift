import Foundation
import Observation
import Paykit
import UIKit

/// A shop's link while Pubky Ring decides about it, as the keychain keeps it, so Ring's return finds it in a relaunched Bitkit.
/// The link lets whoever has it take the approval: it is never logged.
struct PaykitRingShopState: Codable, Equatable {
    enum Step: String, Codable {
        /// Ring is asked to approve Bitkit itself first.
        case signingIn
        /// Ring has the shop's link.
        case waiting
        /// Ring approved the shop, which still needs what the user chose to share.
        case approved
        /// Like `approved`, but Ring couldn't confirm that the shop got its approval.
        case unconfirmed
    }

    let link: String
    let pubky: String
    let returnNonce: String
    let expiresAt: Date
    var choice: PaykitShopConnection.Choice
    var step: Step
}

/// Has Pubky Ring approve the shops of a pubky it manages, one link at a time. Nothing waits for Ring: its return goes on with
/// the saved link, whether or not Bitkit was closed meanwhile. Only then is anything set up or shared.
@MainActor
@Observable
final class PaykitRingShopApproval {
    /// How Ring's turn with a link ended.
    enum Ending: Error, Equatable {
        case approved
        case unconfirmed
        /// Ring approved Bitkit itself, and the shop is next.
        case signedIn
        case cancelled
        /// Ring refused the link for good.
        case refused
        /// As `refused`, since another app the pubky approved has the shop's label.
        case labelTaken
        /// Ring didn't open or its approval didn't go through. The link can be tried again.
        case failed
        /// The link can't be used anymore, so the user starts again from the shop.
        case timedOut
        /// Ring can't be given the link, as it wouldn't return from it. Only another link from the shop can work.
        case unusable
    }

    struct Calls {
        var openRing: (URL) async -> Bool = { await UIApplication.shared.open($0) }
        var isLinked: @MainActor (_ pubky: String) -> Bool = { PubkyProfileManager.isManagedByRing(publicKey: $0) }
        /// Whether Ring may still approve Bitkit itself for `pubky`.
        var isSigningIn: (_ pubky: String) async -> Bool = { await PaykitWalletService.shared.ringSignIn.isOpen(for: $0) }
        var load: () throws -> Data? = { try Keychain.load(key: .paykitRingShop) }
        var save: (Data) throws -> Void = { try Keychain.upsert(key: .paykitRingShop, data: $0) }
        var delete: () throws -> Void = { try Keychain.delete(key: .paykitRingShop) }
        var now: () -> Date = Date.init
    }

    static let shared = PaykitRingShopApproval()

    /// How long a shop waits for the answers to its link.
    private static let lifetime: TimeInterval = 5 * 60
    private static let context = "PaykitRingShopApproval"

    /// The link Ring approved, until what the user chose is shared, or the one whose turn it is now that Ring approved Bitkit
    /// itself. The sheet showing it goes on by itself.
    var approvedLink: String? {
        approved?.link
    }

    private var approved: (link: String, pubky: String, choice: PaykitShopConnection.Choice)?

    @ObservationIgnored private let calls: Calls
    /// Whether the saved link is this launch's own.
    @ObservationIgnored private var isOwn = false

    init(calls: Calls = Calls()) {
        self.calls = calls
    }

    /// Whether Ring may be asked for `pubky`: only for one it manages, as `PubkyProfileManager.isManagedByRing` says.
    func isLinked(_ pubky: String) -> Bool {
        calls.isLinked(pubky)
    }

    /// Whether Ring approved `link` and what the user chose for it is still to be shared.
    func hasApproved(_ link: String) -> Bool {
        load().map { $0.link == link && ($0.step == .approved || $0.step == .unconfirmed) } ?? false
    }

    /// What Ring said about `link`; nil when it wasn't asked or hasn't answered.
    func outcome(of link: String, pubky: String) throws -> AppApprovalOutcome? {
        guard let state = load(), state.link == link else { return nil }
        guard calls.now() < state.expiresAt, PubkyPublicKeyFormat.matches(state.pubky, pubky) else {
            end()
            throw Ending.timedOut
        }
        return switch state.step {
        case .signingIn, .waiting: nil
        case .approved: .completed
        case .unconfirmed: .unconfirmed
        }
    }

    /// What the user had chosen when Ring got the link it approved.
    func approvedChoice(for link: String) -> PaykitShopConnection.Choice? {
        approved?.link == link ? approved?.choice : nil
    }

    /// The pubky Ring approved `link` with. At a cold start Ring's return can come before the profile is loaded.
    func approvedPubky(for link: String) -> String? {
        approved?.link == link ? approved?.pubky : nil
    }

    /// Opens Ring with the shop's own link. Asking again for a link goes on with the time it has left.
    func ask(link: String, pubky: String, choice: PaykitShopConnection.Choice) async throws {
        guard try await calls.openRing(keep(link: link, pubky: pubky, choice: choice, step: .waiting)) else {
            Logger.warn("Pubky Ring did not open for a shop", context: Self.context)
            end(link)
            throw Ending.failed
        }
    }

    /// Keeps the link while Ring approves Bitkit itself, so a relaunched Bitkit can say that the shop didn't get its turn. A lock
    /// ends the wait without the user's doing, so then it stays for `signedIn`. When Ring approved in that moment, the sheet that
    /// opens after the unlock goes on.
    func signIn(
        link: String, pubky: String, choice: PaykitShopConnection.Choice, isLockedSince: () -> Bool, _ signIn: () async throws -> Void
    ) async throws {
        _ = try keep(link: link, pubky: pubky, choice: choice, step: .signingIn)
        do {
            try await signIn()
        } catch {
            if !isLockedSince() {
                end(link)
            }
            throw error
        }
        guard isLockedSince() else {
            end(link)
            return
        }
        throw signedIn()?.ending == .timedOut ? Ending.timedOut : CancellationError()
    }

    /// The shop's turn once Ring approved Bitkit itself; nil when none waits for it.
    func signedIn() -> (link: String, ending: Ending)? {
        guard let state = load(), state.step == .signingIn else { return nil }
        guard isUsable(state) else {
            end()
            return (state.link, .timedOut)
        }
        approved = (state.link, state.pubky, state.choice)
        return (state.link, .signedIn)
    }

    /// Ring didn't approve Bitkit itself, so the shop that waited for it gets no turn.
    /// - Parameter link: The shop whose turn is over; nil for whichever waited.
    func signInEnded(of link: String? = nil) {
        guard let state = load(), state.step == .signingIn, link == nil || link == state.link else { return }
        end()
    }

    /// Takes note of a return from Ring; nil when it isn't the one of the link Ring has.
    func receive(_ url: URL) -> (link: String, ending: Ending)? {
        guard let state = load(), state.step == .waiting, let returned = PaykitRingReturn(url, nonce: state.returnNonce) else { return nil }
        let refusal: Ending? = switch returned {
        case .cancelled: .cancelled
        case .refused: .refused
        case .labelTaken: .labelTaken
        case .sent, .unconfirmed, .failed, .pending: nil
        }
        if let refusal {
            end()
            return (state.link, refusal)
        }
        guard isUsable(state) else {
            end()
            return (state.link, .timedOut)
        }
        return switch returned {
        case .sent: (state.link, advance(state, to: .approved) ? .approved : .failed)
        case .unconfirmed: (state.link, advance(state, to: .unconfirmed) ? .unconfirmed : .failed)
        case .cancelled, .refused, .labelTaken, .failed, .pending: (state.link, .failed)
        }
    }

    /// Goes on with the link an earlier launch left once Ring approved it. One Ring still has waits for its return, and one whose
    /// sign-in is still open waits for that.
    func resume() async -> (link: String, ending: Ending)? {
        guard !isOwn, let pubky = load()?.pubky else { return nil }
        let isSigningIn = await calls.isSigningIn(pubky)
        guard !isOwn, let state = load() else { return nil }
        guard isUsable(state) else {
            end()
            return nil
        }
        switch state.step {
        case .waiting: return nil
        case .signingIn where isSigningIn: return nil
        case .signingIn:
            end()
            return (state.link, .timedOut)
        case .approved, .unconfirmed:
            approved = (state.link, state.pubky, state.choice)
            return (state.link, state.step == .approved ? .approved : .unconfirmed)
        }
    }

    /// Forgets `link`, as once its shop has everything. A newer one that took its place stays.
    func end(_ link: String) {
        if approvedLink == link || load()?.link == link {
            end()
        }
    }

    /// Forgets the link there is, as when the user signs out.
    func end() {
        approved = nil
        do {
            try calls.delete()
        } catch {
            Logger.warn("Saved shop link not deleted: \(type(of: error))", context: Self.context)
        }
    }

    private func isUsable(_ state: PaykitRingShopState) -> Bool {
        calls.now() < state.expiresAt && calls.isLinked(state.pubky)
    }

    /// Saves the link and returns the one that opens Ring for it. A link Ring can't be given is refused with nothing saved.
    private func keep(
        link: String, pubky: String, choice: PaykitShopConnection.Choice, step: PaykitRingShopState.Step
    ) throws -> URL {
        let saved = load().flatMap { $0.link == link && PubkyPublicKeyFormat.matches($0.pubky, pubky) ? $0 : nil }
        let nonce = try saved?.returnNonce ?? PaykitEnrollmentState.secureRandom(16).hex
        guard let ringLink = PaykitRingLink.request(authUrl: link, pubky: pubky, nonce: nonce) else { throw Ending.unusable }
        try save(PaykitRingShopState(
            link: link, pubky: pubky, returnNonce: nonce,
            expiresAt: saved?.expiresAt ?? calls.now().addingTimeInterval(Self.lifetime), choice: choice, step: step
        ))
        approved = nil
        return ringLink
    }

    /// When this fails the user can try again, and Ring returns at once for a link it approved before.
    private func advance(_ saved: PaykitRingShopState, to step: PaykitRingShopState.Step) -> Bool {
        var state = saved
        state.step = step
        do {
            try save(state)
        } catch {
            Logger.warn("Approved shop link not saved: \(type(of: error))", context: Self.context)
            return false
        }
        approved = (state.link, state.pubky, state.choice)
        return true
    }

    private func save(_ state: PaykitRingShopState) throws {
        try calls.save(JSONEncoder().encode(state))
        isOwn = true
    }

    private func load() -> PaykitRingShopState? {
        do {
            return try calls.load().map { try JSONDecoder().decode(PaykitRingShopState.self, from: $0) }
        } catch {
            Logger.warn("Saved shop link not read: \(type(of: error))", context: Self.context)
            return nil
        }
    }
}
