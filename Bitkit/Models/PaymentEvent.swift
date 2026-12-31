/// The outcome of a Lightning payment, which `LightningService` reports to the app.
enum PaymentEvent: Equatable {
    case received(paymentId: String?, paymentHash: String, amountMsat: UInt64)
    case successful(paymentId: String?, paymentHash: String, paymentPreimage: String?, feePaidMsat: UInt64?)
    case failed(paymentId: String?, paymentHash: String?, reason: PaymentFailureReason?)
}

/// Why a Lightning payment failed. The case names are shown as the failure type on the send error screen.
enum PaymentFailureReason {
    case recipientRejected
    case userAbandoned
    case retriesExhausted
    case paymentExpired
    case routeNotFound
    case unexpectedError
    case unknownRequiredFeatures
    case invoiceRequestExpired
    case invoiceRequestRejected
    case blindedPathCreationFailed
}
