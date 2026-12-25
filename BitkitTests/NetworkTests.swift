@testable import Bitkit
import LDKNode
import XCTest

final class NetworkTests: XCTestCase {
    /// Spark exit records, their UserDefaults keys and the wallet backup hold these names.
    func testNamesAreTheOnesAlreadySaved() {
        let networks: [(Bitkit.Network, LDKNode.Network, String)] = [
            (.bitcoin, .bitcoin, "bitcoin"),
            (.testnet, .testnet, "testnet"),
            (.signet, .signet, "signet"),
            (.regtest, .regtest, "regtest"),
        ]
        for (network, ldk, name) in networks {
            XCTAssertEqual("\(network)", name)
            XCTAssertEqual("\(ldk)", name)
            XCTAssertEqual(network.ldk, ldk)
        }
    }
}
