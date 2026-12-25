import BitkitCore
import Foundation

/// What paying an address from spending costs, or why spending can't pay it.
enum PaykitSpendingQuote: Equatable {
    /// The most it costs, and the public key of the provider when a Pubky Swap carries it.
    case fee(sats: UInt64, swapProvider: String?)
    /// Spending doesn't hold the amount and its fee.
    case balanceShort
    /// Spark takes one withdrawal to a contact at a time, and an earlier one is still settling.
    case withdrawalSettling
    /// Nothing carries the payment from spending to the address now.
    case noRoute

    /// Spark as a quote finds it.
    struct Spark {
        /// What a withdrawal may take, fee included; 0 while Spark can't withdraw.
        var balanceSats: UInt64
        var isWithdrawalSettling: Bool

        /// A withdrawal may take the whole balance, unlike a Lightning payment, which keeps Spark's service fee back. An
        /// emergency exit refuses every withdrawal.
        @MainActor static var live: Spark {
            let spark = SparkManager.shared
            return Spark(
                balanceSats: spark.isReady && !spark.isExiting ? spark.balanceSats : 0, isWithdrawalSettling: spark.isContactWithdrawalSettling
            )
        }
    }

    /// Quotes `sats` to `address`: Spark's withdrawal fee when its balance covers the amount and that fee, else the Pubky
    /// Swap's own fee and the most its hold invoice may pay in routing. Only asks for quotes: it reserves and commits
    /// nothing.
    @MainActor
    static func quote(address: String, sats: UInt64, lightningSats: UInt64) async -> PaykitSpendingQuote {
        let spark = SparkManager.shared
        return await quote(
            address: address, sats: sats, lightningSats: lightningSats,
            spark: .live,
            sparkFee: { try await spark.withdrawalFeeSats(to: address, amountSats: sats) },
            swap: { try await swap(address: address, sats: sats, lightningSats: lightningSats) }
        )
    }

    /// While an earlier withdrawal settles nothing is quoted, a swap neither: it may be the same payment, still unsettled.
    static func quote(
        address: String,
        sats: UInt64,
        lightningSats: UInt64,
        spark: Spark,
        sparkFee: () async throws -> UInt64,
        swap: () async throws -> PubkySwapRouteQuote?
    ) async -> PaykitSpendingQuote {
        guard sats > 0, PaykitBitcoin.onchainIdentifier(address: address) != nil else { return .noRoute }
        var isShort = sats > max(lightningSats, spark.balanceSats)
        if spark.isWithdrawalSettling {
            return isShort ? .balanceShort : .withdrawalSettling
        }
        if spark.balanceSats >= sats {
            do {
                let fee = try await sparkFee()
                if SparkManager.fitsBalance(amountSats: sats, feeSats: fee, balanceSats: spark.balanceSats) {
                    return .fee(sats: fee, swapProvider: nil)
                }
                isShort = true
            } catch {
                Logger.warn("Spark quoted no withdrawal for a Paykit payment: \(error)", context: "PaykitSpendingQuote")
            }
        }
        guard !Task.isCancelled else { return .noRoute }
        do {
            if let swap = try await swap() {
                let fee = PubkySwapsRouteService.reviewedFeeSats(sats: sats, debitSats: swap.debitSat)
                return .fee(sats: fee, swapProvider: swap.providerPubky)
            }
        } catch {
            Logger.warn("No Pubky Swaps route for a Paykit payment: \(error)", context: "PaykitSpendingQuote")
        }
        return isShort ? .balanceShort : .noRoute
    }

    /// A Pubky Swap that delivers exactly `sats` to `address`, funded over Lightning, by any of the user's providers or only
    /// by `provider`; nil when there is none.
    static func swap(address: String, sats: UInt64, lightningSats: UInt64, provider: String? = nil) async throws -> PubkySwapRouteQuote? {
        guard PubkySwapsRouteService.isEnabled, let identifier = PaykitBitcoin.onchainIdentifier(address: address) else { return nil }
        let route = try await PubkySwapsRouteService.quote(
            amountSats: sats,
            endpoint: BitkitCore.PaykitEndpoint(methodId: identifier, value: address),
            lightningSpendableSats: lightningSats,
            onchainSpendableSats: 0,
            contacts: provider == nil ? PubkySwapsRouteService.savedContacts() : [],
            provider: provider
        )
        guard case let .swap(quote) = route, quote.deliveredSat == sats, OnchainAddress.isSame(quote.endpoint.value, address),
              quote.debitSat >= sats
        else {
            // Only the route's kind: its payload names addresses and swap IDs.
            Logger.info("No Pubky Swaps route: \(String(describing: route).prefix { $0 != "(" })", context: "PaykitSpendingQuote")
            return nil
        }
        return quote
    }
}
