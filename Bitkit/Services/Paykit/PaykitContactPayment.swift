import Paykit

/// How a contact can be paid without a request, asked before the user enters an amount.
enum PaykitContactPayment: Equatable {
    case open([PaykitDestination])
    case failure(messageKey: String)

    private static let withoutDetails: Set = ["waiting_for_list", "no_destination"]

    /// Asks for the contact's own details for this wallet. Only a contact that shared none is paid at its public ones.
    static func resolve(
        _ publicKey: String,
        includesUsdt: Bool,
        canPayPublicEndpoints: Bool = PaykitFeatureFlags.canPayPublicEndpoints,
        host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async throws -> PaykitContactPayment {
        for isPublic in canPayPublicEndpoints ? [false, true] : [false] {
            do {
                let destinations = try await destinations(of: publicKey, includesUsdt: includesUsdt, isPublic: isPublic, host: host)
                return destinations.isEmpty ? .failure(messageKey: "slashtags__error_pay_not_opened_msg") : .open(destinations)
            } catch let error as WalletError {
                guard let code = PaykitWalletRequests.failure(of: error)?.code() else { throw error }
                guard withoutDetails.contains(code) else { return .failure(messageKey: messageKey(for: error)) }
            }
        }
        return .failure(messageKey: "slashtags__error_pay_empty_msg")
    }

    /// Whether a pubky lists public details this wallet can pay.
    static func hasPublicDestinations(
        _ publicKey: String,
        includesUsdt: Bool,
        canPayPublicEndpoints: Bool = PaykitFeatureFlags.canPayPublicEndpoints,
        host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async throws -> Bool {
        guard canPayPublicEndpoints else { return false }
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
                let saysWithoutDetails = PaykitWalletRequests.failure(of: error).map { withoutDetails.contains($0.code()) } ?? false
                refusal = saysWithoutDetails ? refusal ?? error : error
            }
        }
        if destinations.isEmpty, let refusal {
            throw refusal
        }
        return destinations
    }
}
