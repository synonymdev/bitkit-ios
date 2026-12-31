import Paykit

/// How a contact can be paid without a request, asked before the user enters an amount.
enum PaykitContactPayment: Equatable {
    case open([PaykitDestination])
    case failure(messageKey: String)
    /// Nothing tells how earlier payments to the contact ended, which the user is asked about before paying it again.
    case earlierOpen(PaykitPayAgain)

    /// How long Bitkit 3.2 waited for a contact's own details.
    static let listWait: Duration = .seconds(12)

    private static let unanswered = "wallet__payment_request_identity_unconfirmed"

    /// `agreed` is what the user said to `earlierOpen` before.
    static func resolve(
        _ publicKey: String, includesUsdt: Bool, agreed: PaykitPayAgain? = nil, host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async throws -> PaykitContactPayment {
        // Asked before Paykit is, which may wait for the contact's details only because of that payment.
        switch host.contactHold(publicKey) {
        case .underWay: return .failure(messageKey: "usdt__error_pending")
        case .unknown: return .failure(messageKey: "wallet__contact_pay_refused")
        case let .open(again) where agreed?.covers(again) != true: return .earlierOpen(again)
        case .open, nil: break
        }
        do {
            let found = try await afterList(of: publicKey, host: host) {
                try await host.stoppingWaits {
                    try await privateFirst(publicKey, host: host) {
                        try await destinations(of: publicKey, includesUsdt: includesUsdt, isPublic: $0, host: host)
                    }
                }
            }
            return found.isEmpty ? .failure(messageKey: "slashtags__error_pay_not_opened_msg") : .open(found)
        } catch let error as WalletError where code(error) != nil {
            Logger.warn("A contact can't be paid now: \(PaykitWalletService.describe(error))", context: "PaykitContactPayment")
            return .failure(messageKey: code(error) == "no_destination" ? "slashtags__error_pay_empty_msg" : messageKey(for: error))
        } catch let refused as PaykitSendRefused {
            Logger.warn("A contact can't be paid now: \(refused.reason)", context: "PaykitContactPayment")
            return .failure(messageKey: refused == .noAnswer ? unanswered : "wallet__contact_pay_refused")
        }
    }

    /// `error`, unless it says that the contact's list is waited for and the wallet's feed can't be read: Paykit says so also when it
    /// couldn't ask for a list, which tells nothing about the contact.
    static func checked(_ error: Error, host: PaykitRequestsHost) async -> Error {
        guard let refusal = error as? WalletError, code(refusal) == "waiting_for_list" else { return error }
        do {
            return try await host.isFeedReadable() ? error : PaykitSendRefused.noAnswer
        } catch {
            return error
        }
    }

    /// Paykit asks the contact for a list itself, so `ask` runs again only once one arrives.
    private static func afterList(
        of publicKey: String, host: PaykitRequestsHost, _ ask: () async throws -> [PaykitDestination]
    ) async throws -> [PaykitDestination] {
        // From before the first ask, so none arrives unseen.
        let arrivals = host.listArrivals(from: publicKey, within: listWait)
        var refusal: WalletError
        do {
            return try await ask()
        } catch let error as WalletError where code(error) == "waiting_for_list" {
            // No list can arrive then either.
            let checked = await checked(error, host: host)
            guard let stillWaiting = checked as? WalletError else { throw checked }
            refusal = stillWaiting
        }
        // A contact who never sent a list may not have added this wallet back. A later tap finds the one Paykit asked for now.
        guard host.hasSentList(publicKey) else { throw refusal }
        for await _ in arrivals {
            do {
                return try await ask()
            } catch let error as WalletError where code(error) == "waiting_for_list" {
                refusal = error
            }
        }
        try Task.checkCancellation()
        throw refusal
    }

    /// Asks for the contact's own details for this wallet, and for its public ones only when `isPaidPublicly`.
    static func privateFirst(
        _ publicKey: String, sharedOwn: Bool = false, host: PaykitRequestsHost, _ ask: (_ isPublic: Bool) async throws -> [PaykitDestination]
    ) async throws -> [PaykitDestination] {
        do {
            return try await ask(false)
        } catch let error as WalletError {
            guard try await isPaidPublicly(publicKey, sharedOwn: sharedOwn, refusal: error, host: host) else { throw error }
            return try await ask(true)
        }
    }

    /// Whether the contact is paid at its public details, as Paykit refused its own ones with `refusal`. A saved contact, and one
    /// that `sharedOwn` with this payment before, is only when its apps send no private lists: any other may have none that can be
    /// used yet, or any more.
    static func isPaidPublicly(
        _ publicKey: String, sharedOwn: Bool = false, refusal: WalletError, host: PaykitRequestsHost
    ) async throws -> Bool {
        switch code(refusal) {
        case "no_private_lists": true
        case "waiting_for_list", "no_destination": sharedOwn ? false : try await !host.isContact(publicKey)
        default: false
        }
    }

    private static func code(_ error: WalletError) -> String? {
        PaykitWalletService.hadNoAnswer(error) ? PaykitSendRefused.noAnswer.reason : PaykitWalletRequests.failure(of: error)?.code()
    }

    /// Whether a pubky lists public details this wallet can pay.
    static func hasPublicDestinations(
        _ publicKey: String, includesUsdt: Bool, host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async throws -> Bool {
        do {
            return try await host.stoppingWaits {
                try await !destinations(of: publicKey, includesUsdt: includesUsdt, isPublic: true, host: host).isEmpty
            }
        } catch let error as WalletError where PaykitWalletRequests.failure(of: error) != nil {
            return false
        }
    }

    /// Why a contact can't be paid now, as the user reads it.
    static func messageKey(for error: WalletError) -> String {
        switch code(error) {
        // It never shared a list, or the one it shared is used up or expired.
        case "waiting_for_list": return "contacts__pay_private_link_pending"
        // The contact did share details; this phone's clock only keeps them from being used.
        case "waiting_for_list_clock_behind": return "wallet__contact_pay_clock_behind"
        case "unsupported_endpoint": return "slashtags__error_pay_not_opened_msg"
        case let code:
            let otherwise = if case .RetryLater = error {
                "other__try_again"
            } else {
                "wallet__contact_pay_refused"
            }
            return PaymentRequestDisplay.refusalKey(code, isRequest: false, otherwise: otherwise)
        }
    }

    /// Paykit is asked for the smallest amount in each currency, since the user enters the real one later.
    private static func destinations(
        of publicKey: String, includesUsdt: Bool, isPublic: Bool, host: PaykitRequestsHost
    ) async throws -> [PaykitDestination] {
        let amounts = [PaykitBitcoin.amount(sats: 1)] + (includesUsdt ? [PaykitUsdt.amount(units: 1)] : [])
        var destinations: [PaykitDestination] = []
        var refusal: WalletError?
        for amount in amounts {
            do {
                destinations += try await host.destinations(ofContact: publicKey, amount: amount, isEntered: false, isPublic: isPublic)
            } catch let error as WalletError {
                // One read that failed leaves open whether the contact shared details.
                let sharedNone = ["waiting_for_list", "no_destination", "no_private_lists"].contains(code(error))
                refusal = sharedNone ? refusal ?? error : error
            } catch let refused as PaykitSendRefused where refused == .noAnswer && !destinations.isEmpty {
                // What there is can be paid.
                break
            }
        }
        if destinations.isEmpty, let refusal {
            throw refusal
        }
        return destinations
    }
}
