@testable import Bitkit
import XCTest

final class NetworkTests: XCTestCase {
    /// Spark exit records, their UserDefaults keys and the wallet backup hold these names.
    func testNamesAreTheOnesAlreadySaved() {
        let networks: [(Bitkit.Network, String)] = [
            (.bitcoin, "bitcoin"), (.testnet, "testnet"), (.signet, "signet"), (.regtest, "regtest"),
        ]
        for (network, name) in networks {
            XCTAssertEqual("\(network)", name)
        }
    }
}
