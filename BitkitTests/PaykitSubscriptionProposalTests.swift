@testable import Bitkit
import UIKit
import XCTest

final class PaykitSubscriptionProposalTests: XCTestCase {
    private func draft(name: String = "Support", description: String = "", iconData: Data? = nil) -> PaykitSubscriptionDraft {
        var draft = PaykitSubscriptionDraft.empty
        draft.name = name
        draft.description = description
        draft.iconData = iconData
        return draft
    }

    func testMetadataCarriesTheNameTheDescriptionAndTheIcon() throws {
        let json = try draft(name: " Monthly support ", description: " Thank you ").metadataJson(iconURI: "pubky://creator/icon")

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(object["note"] as? String, "Monthly support")
        let metadata = PaykitSubscriptionMetadata(json: json)
        XCTAssertEqual(metadata.description, "Thank you")
        XCTAssertEqual(metadata.iconURI, "pubky://creator/icon")
        XCTAssertEqual(metadata.benefits, [])
        XCTAssertNil(try PaykitSubscriptionMetadata(json: draft().metadataJson(iconURI: nil)).iconURI)
    }

    /// What the text fields hold at most, in the longest characters there are.
    func testSizeCountsUTF8AndJSONEscapingRatherThanCharacters() throws {
        XCTAssertNoThrow(try draft(name: String(repeating: "a", count: 256), description: String(repeating: "a", count: 1024))
            .metadataJson(iconURI: PaykitSubscriptionDraft.reservedIconURI))
        XCTAssertNoThrow(try draft(description: String(repeating: "💜", count: 1024)).metadataJson(iconURI: nil))

        for description in [String(repeating: "👩‍👩‍👧‍👦", count: 1024), String(repeating: "\u{1}", count: 4000)] {
            XCTAssertThrowsError(try draft(description: description).metadataJson(iconURI: nil)) { error in
                XCTAssertEqual(error as? PaykitRequestsError, .subscriptionTooLong)
            }
        }
    }

    @MainActor
    func testSubscriptionIconIsDownsampledAndInvalidDataIsRejected() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1200), format: format).image { context in
            UIColor.purple.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2400, height: 1200))
        }
        let input = try XCTUnwrap(image.pngData())
        let compressed = try PaykitSubscriptionDraft.compressedIcon(input)
        let output = try XCTUnwrap(UIImage(data: compressed)?.cgImage)
        XCTAssertEqual(output.width, 400)
        XCTAssertEqual(output.height, 200)
        XCTAssertThrowsError(try PaykitSubscriptionDraft.compressedIcon(Data([0, 1, 2])))
    }
}
