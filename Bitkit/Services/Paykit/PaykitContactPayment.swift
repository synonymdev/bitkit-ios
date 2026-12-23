import Paykit

/// How a contact can be paid without a request, asked before the user enters an amount.
enum PaykitContactPayment: Equatable {
    case open([PaykitDestination])
    case failure(messageKey: String)

    static func resolve(
        _ publicKey: String, includesUsdt: Bool, host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async throws -> PaykitContactPayment {
        do {
            let found = try await privateFirst {
                try await destinations(of: publicKey, includesUsdt: includesUsdt, isPublic: $0, host: host)
            }
            return found.isEmpty ? .failure(messageKey: "slashtags__error_pay_not_opened_msg") : .open(found)
        } catch let error as WalletError where PaykitWalletRequests.failure(of: error) != nil {
            Logger.warn("A contact can't be paid now: \(PaykitWalletService.describe(error))", context: "PaykitContactPayment")
            return .failure(messageKey: sharedNoDetails(error) ? "slashtags__error_pay_empty_msg" : messageKey(for: error))
        } catch is PaykitSendRefused {
            return .failure(messageKey: "wallet__contact_pay_refused")
        }
    }

    /// Asks for the contact's own details for this wallet. Only a contact that shared none is asked for its public ones: a
    /// read that failed says nothing about what it shared.
    static func privateFirst(_ ask: (_ isPublic: Bool) async throws -> [PaykitDestination]) async throws -> [PaykitDestination] {
        do {
            return try await ask(false)
        } catch let ownError as WalletError where sharedNoDetails(ownError) {
            do {
                return try await ask(true)
            } catch let error as WalletError where sharedNoDetails(error) {
                throw ownError
            }
        }
    }

    private static func sharedNoDetails(_ error: WalletError) -> Bool {
        ["waiting_for_list", "no_destination"].contains(PaykitWalletRequests.failure(of: error)?.code())
    }

    /// Whether a pubky lists public details this wallet can pay.
    static func hasPublicDestinations(
        _ publicKey: String, includesUsdt: Bool, host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async throws -> Bool {
        do {
            return try await !destinations(of: publicKey, includesUsdt: includesUsdt, isPublic: true, host: host).isEmpty
        } catch let error as WalletError where PaykitWalletRequests.failure(of: error) != nil {
            return false
        }
    }

    /// Why a contact can't be paid now, as the user reads it.
    static func messageKey(for error: WalletError) -> String {
        switch PaykitWalletRequests.failure(of: error)?.code() {
        // The contact did share details; this phone's clock only keeps them from being used.
        case "waiting_for_list_clock_behind": return "wallet__contact_pay_clock_behind"
        case "unsupported_endpoint": return "slashtags__error_pay_not_opened_msg"
        case let code:
            let otherwise = if case .RetryLater = error {
                "other__try_again"
            } else {
                "wallet__contact_pay_refused"
            }
            return PaymentRequestDisplay.refusalKey(code ?? "", otherwise: otherwise)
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
                refusal = sharedNoDetails(error) ? refusal ?? error : error
            }
        }
        if destinations.isEmpty, let refusal {
            throw refusal
        }
        return destinations
    }
}
