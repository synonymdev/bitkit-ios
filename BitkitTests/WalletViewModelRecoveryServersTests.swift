@testable import Bitkit
import XCTest

@MainActor
final class WalletViewModelRecoveryServersTests: XCTestCase {
    func testWalletViewModelHandsRecoveryTheSavedServers() throws {
        let suiteName = "WalletViewModelRecoveryServersTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let lightningService = Bitkit.LightningService.shared
        let previousSavedServerUrls = lightningService.savedServerUrls
        defer { lightningService.savedServerUrls = previousSavedServerUrls }

        let electrumConfigService = Bitkit.ElectrumConfigService(defaults: defaults)
        let rgsConfigService = Bitkit.RgsConfigService(defaults: defaults)
        _ = WalletViewModel(
            lightningService: lightningService,
            electrumConfigService: electrumConfigService,
            rgsConfigService: rgsConfigService,
            transferService: TransferService(lightningService: lightningService),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager()
        )

        let custom = Bitkit.ElectrumServer(host: "custom.example.com", port: 50002, protocolType: .ssl)
        electrumConfigService.saveServerConfig(custom)
        rgsConfigService.saveServerUrl("https://rgs.example.com/snapshot")

        let servers = lightningService.savedServerUrls()
        XCTAssertEqual(servers.electrum, custom.fullUrl)
        XCTAssertEqual(servers.rgs, "https://rgs.example.com/snapshot")
    }

    /// What the index in VSS says of a restored wallet holds until a node can write one of its own. A restart after a
    /// server change starts the node without the wallet view model.
    func testEveryStartOfTheNodeIsToldToTheOnchainWalletFirst() async {
        let lightningService = Bitkit.LightningService.shared
        let previous = lightningService.beforeNodeStarts
        defer { lightningService.beforeNodeStarts = previous }
        var starts: [Int] = []
        lightningService.beforeNodeStarts = { starts.append($0) }
        do {
            try await lightningService.start()
            XCTFail("no node is set up")
        } catch {}
        XCTAssertEqual(starts, [lightningService.currentWalletIndex])
    }

    func testWalletViewModelTellsTheOnchainWalletOfTheStart() async {
        let lightningService = Bitkit.LightningService.shared
        let previous = lightningService.beforeNodeStarts
        let previousServers = lightningService.savedServerUrls
        defer {
            lightningService.beforeNodeStarts = previous
            lightningService.savedServerUrls = previousServers
        }
        var isDefault = false
        lightningService.beforeNodeStarts = { _ in isDefault = true }
        _ = WalletViewModel(
            lightningService: lightningService,
            transferService: TransferService(lightningService: lightningService),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager()
        )
        // A wallet nobody has: nothing is written
        await lightningService.beforeNodeStarts(9999)
        XCTAssertFalse(isDefault)
    }
}
