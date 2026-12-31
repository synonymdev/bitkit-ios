import Foundation

enum LightningPaymentDirection {
    case inbound
    case outbound
}

enum LightningPaymentStatus {
    case pending
    case succeeded
    case failed
}

/// A Lightning payment, or a USDT send from Spending, as its activity is saved from.
struct LightningPayment {
    /// The payment hash, or the Spark payment id of a USDT send.
    let id: String
    let direction: LightningPaymentDirection
    let status: LightningPaymentStatus
    let amountSats: UInt64
    var feeSats: UInt64 = 0
    var invoice: String?
    var description: String?
    var preimage: String?
    /// In seconds since 1970.
    let timestamp: UInt64
}

/// An earlier attempt to pay the invoice may still go through, so this one was not made.
struct DuplicateLightningPayment: LocalizedError {
    /// Nil for an invoice that can't be read, which can't be compared with earlier attempts.
    let paymentHash: String?

    var errorDescription: String? {
        "An earlier attempt to pay '\(paymentHash ?? "")' is still pending"
    }
}
