@testable import Bitkit
import SwiftUI
import XCTest

final class FontsTests: XCTestCase {
    func testAddressFontKeepsItsSizeAtTheDefaultTextSize() {
        XCTAssertEqual(Fonts.scaledSize(15, for: .large), 15, accuracy: 0.01)
    }

    func testAddressFontGrowsWithLargerTextSizes() {
        let xLarge = Fonts.scaledSize(15, for: .xLarge)
        let accessibility = Fonts.scaledSize(15, for: .accessibility3)
        XCTAssertGreaterThan(xLarge, 15)
        XCTAssertGreaterThan(accessibility, xLarge)
    }
}
