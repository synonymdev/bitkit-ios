import LDKNode

/// An event `LightningService` reports to the app.
enum NodeEvent {
    case payment(PaymentEvent)
    /// Any ldk-node event that is not a payment outcome: on-chain, channel, sync and probe events.
    case ldk(Event)

    init(ldk event: Event) {
        self = switch event {
        case let .paymentReceived(paymentId, paymentHash, amountMsat, _):
            .payment(.received(paymentId: paymentId, paymentHash: paymentHash, amountMsat: amountMsat))
        case let .paymentSuccessful(paymentId, paymentHash, paymentPreimage, feePaidMsat):
            .payment(.successful(
                paymentId: paymentId,
                paymentHash: paymentHash,
                paymentPreimage: paymentPreimage,
                feePaidMsat: feePaidMsat
            ))
        case let .paymentFailed(paymentId, paymentHash, reason):
            .payment(.failed(paymentId: paymentId, paymentHash: paymentHash, reason: reason.map(PaymentFailureReason.init(ldk:))))
        default:
            .ldk(event)
        }
    }
}

/// The outcome of a Lightning payment, whichever rail it went over.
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

    init(ldk reason: LDKNode.PaymentFailureReason) {
        self = switch reason {
        case .recipientRejected: .recipientRejected
        case .userAbandoned: .userAbandoned
        case .retriesExhausted: .retriesExhausted
        case .paymentExpired: .paymentExpired
        case .routeNotFound: .routeNotFound
        case .unexpectedError: .unexpectedError
        case .unknownRequiredFeatures: .unknownRequiredFeatures
        case .invoiceRequestExpired: .invoiceRequestExpired
        case .invoiceRequestRejected: .invoiceRequestRejected
        case .blindedPathCreationFailed: .blindedPathCreationFailed
        }
    }
}
