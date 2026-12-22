import Paykit

/// How a contact can be paid without a request, asked before the user enters an amount.
enum PaykitContactPayment: Equatable {
    case open([PaykitDestination])
    case failure(messageKey: String)

    private static let withoutDetails: Set = ["waiting_for_list", "no_destination"]

    /// Asks for the contact's own details for this wallet first. Only a contact without any is paid at its public ones.
    static func resolve(
        _ publicKey: String,
        includesUsdt: Bool,
        host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async throws -> PaykitContactPayment {
        do {
            let destinations = try await destinations(of: publicKey, includesUsdt: includesUsdt, isPublic: false, host: host)
            guard destinations.isEmpty else { return .open(destinations) }
        } catch let error as WalletError {
            guard let code = PaykitWalletRequests.failure(of: error)?.code() else { throw error }
            // The contact did share details; this phone's clock only keeps them from being used.
            guard code != "waiting_for_list_clock_behind" else { return .failure(messageKey: "wallet__contact_pay_clock_behind") }
            guard withoutDetails.contains(code) else {
                return .failure(messageKey: PaymentRequestDisplay.refusalKey(code, otherwise: "wallet__contact_pay_refused"))
            }
        }
        let destinations = try await publicDestinations(of: publicKey, includesUsdt: includesUsdt, host: host)
        guard destinations.isEmpty else { return .open(destinations) }
        return .failure(messageKey: "slashtags__error_pay_empty_msg")
    }

    /// The public details of a pubky this wallet can pay, none when Paykit refuses them all.
    static func publicDestinations(
        of publicKey: String, includesUsdt: Bool, host: PaykitRequestsHost = PaykitWalletRequests.shared
    ) async throws -> [PaykitDestination] {
        do {
            return try await destinations(of: publicKey, includesUsdt: includesUsdt, isPublic: true, host: host)
        } catch let error as WalletError where PaykitWalletRequests.failure(of: error) != nil {
            return []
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
                refusal = refusal ?? error
            }
        }
        if destinations.isEmpty, let refusal {
            throw refusal
        }
        return destinations
    }
}
