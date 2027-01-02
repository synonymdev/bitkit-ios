import Foundation
import ImageIO
import UIKit

/// What the user enters to propose a subscription.
struct PaykitSubscriptionDraft: Hashable {
    /// Paykit's largest request, 16 KiB of JSON, less room for all it holds beside the name and the description. Paykit sends
    /// a larger one all the same, and the payer's app drops it without a word.
    static let maximumContentBytes = 16 * 1024 - 2 * 1024
    /// As long as the link of an uploaded icon, so a proposal too long for one is refused before its icon goes public.
    static let reservedIconURI = "pubky://" + String(repeating: "x", count: 122)

    var amount: PaykitAmount
    /// The endpoint identifiers it may be paid at; nil for all this wallet has for its asset.
    var acceptedPaymentEndpointIdentifiers: [String]?
    var name: String
    var description: String
    var frequency: SubscriptionFrequency
    /// How long the offer stays open, counted from when it is proposed.
    var expiration: PaymentRequestExpiration
    var iconData: Data?

    static var empty: PaykitSubscriptionDraft {
        PaykitSubscriptionDraft(
            amount: PaykitAmount(asset: .btc, atomic: 0), name: "", description: "", frequency: .monthly,
            expiration: .week, iconData: nil
        )
    }

    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The name, the description and the icon as `PaykitSubscriptionMetadata` reads them.
    func metadataJson(iconURI: String?) throws -> Data {
        var subscription: [String: Any] = [
            "version": 1,
            "description": description.trimmingCharacters(in: .whitespacesAndNewlines),
            "benefits": [String](),
        ]
        subscription["icon_uri"] = iconURI
        let json = try JSONSerialization.data(
            withJSONObject: ["note": trimmedName, "subscription": subscription], options: [.sortedKeys, .withoutEscapingSlashes]
        )
        // The name goes out a second time, as the payment reference.
        let reference = try JSONEncoder().encode(trimmedName)
        guard json.count + reference.count <= Self.maximumContentBytes else { throw PaykitRequestsError.subscriptionTooLong }
        return json
    }

    static func compressedIcon(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 400,
              ] as CFDictionary),
              let compressed = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.8)
        else { throw PaykitRequestsError.requestUnavailable }
        return compressed
    }
}
